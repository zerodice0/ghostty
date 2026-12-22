const std = @import("std");
const assert = @import("../../quirks.zig").inlineAssert;
const testing = std.testing;
const tripwire = @import("../../tripwire.zig");
const Allocator = std.mem.Allocator;
const point = @import("../point.zig");
const highlight = @import("../highlight.zig");
const size = @import("../size.zig");
const FlattenedHighlight = highlight.Flattened;
const TrackedHighlight = highlight.Tracked;
const PageList = @import("../PageList.zig");
const Pin = PageList.Pin;
const Screen = @import("../Screen.zig");
const Terminal = @import("../Terminal.zig");
const ActiveSearch = @import("active.zig").ActiveSearch;
const PageListSearch = @import("pagelist.zig").PageListSearch;
const SlidingWindow = @import("sliding_window.zig").SlidingWindow;

const log = std.log.scoped(.search_screen);

const reloadActive_tw = tripwire.module(enum {
    history_append_new,
}, ScreenSearch.reloadActive);

/// Searches for a needle within a Screen, handling active area updates,
/// pages being pruned from the screen (e.g. scrollback limits), and more.
///
/// Unlike our lower-level searchers (like ActiveSearch and PageListSearch),
/// this will cache and store all search results so the caller can re-access
/// them as needed. This structure does this because it is intended to help
/// the caller handle the case where the Screen is changing while the user
/// is searching.
///
/// An inactive screen can continue to be searched in the background, and when
/// screen state changes, the renderer/caller can access the existing search
/// results without needing to re-search everything. This prevents a particularly
/// nasty UX where going to alt screen (e.g. neovim) and then back would
/// restart the full scrollback search.
pub const ScreenSearch = struct {
    const LiveNodes = std.AutoHashMapUnmanaged(*PageList.List.Node, u64);
    const max_edit_candidates = 4096;
    const max_edit_pages = 32;

    const StoredHighlight = struct {
        const Chunks = std.MultiArrayList(FlattenedHighlight.Chunk);
        const InlineChunk = struct {
            bytes: [Chunks.capacityInBytes(1)]u8 align(@alignOf(FlattenedHighlight.Chunk)),
        };

        top_x: size.CellCountInt,
        bot_x: size.CellCountInt,
        chunks: union(enum) {
            one: InlineChunk,
            many: Chunks,
        },

        fn init(alloc: Allocator, hl: FlattenedHighlight) Allocator.Error!StoredHighlight {
            var result: StoredHighlight = .{
                .top_x = hl.top_x,
                .bot_x = hl.bot_x,
                .chunks = if (hl.chunks.len == 1) .{ .one = undefined } else .{
                    .many = try hl.chunks.clone(alloc),
                },
            };
            if (result.chunks == .one) {
                var chunks = singleView(&result.chunks.one.bytes);
                chunks.set(0, hl.chunks.get(0));
            }
            return result;
        }

        fn singleView(bytes: *[Chunks.capacityInBytes(1)]u8) Chunks {
            return .{ .bytes = bytes, .len = 1, .capacity = 1 };
        }

        /// The returned chunks borrow storage from this result.
        fn view(self: *const StoredHighlight) FlattenedHighlight {
            return .{
                .top_x = self.top_x,
                .bot_x = self.bot_x,
                .chunks = switch (self.chunks) {
                    .one => |*one| singleView(@constCast(&one.bytes)),
                    .many => |many| many,
                },
            };
        }

        fn deinit(self: *StoredHighlight, alloc: Allocator) void {
            switch (self.chunks) {
                .one => {},
                .many => |*many| many.deinit(alloc),
            }
        }
    };

    /// The screen being searched.
    screen: *Screen,

    /// The active area search state
    active: ActiveSearch,

    /// The history (scrollback) search state. May be null if there is
    /// no history yet.
    history: ?HistorySearch,

    /// Current state of the search, a state machine.
    state: State,

    /// The currently selected match, if any. As the screen contents
    /// change or get pruned, the screen search will do its best to keep
    /// this accurate.
    selected: ?SelectedMatch = null,

    /// The results found so far. These are stored separately because history
    /// is mostly immutable once found, while active area results may
    /// change. This lets us easily reset the active area results for a
    /// re-search scenario.
    history_results: std.Deque(StoredHighlight),
    active_results: std.ArrayList(StoredHighlight),

    /// The revision at which the cached history was last validated.
    history_revision: u64,
    /// A buffered history page can yield a stale match after validation.
    /// Only this suffix needs checking if the live list is still unchanged.
    history_unvalidated_from: ?usize = null,

    /// The dimensions of the screen. When this changes we need to
    /// restart the whole search, currently.
    rows: size.CellCountInt,
    cols: size.CellCountInt,

    pub const SelectedMatch = struct {
        /// Index from the end of the match list (0 = most recent match)
        idx: usize,

        /// Tracked highlight so we can detect movement.
        highlight: TrackedHighlight,

        pub fn deinit(self: *SelectedMatch, screen: *Screen) void {
            self.highlight.deinit(screen);
        }
    };

    /// History search state.
    const HistorySearch = struct {
        /// The actual searcher state.
        searcher: PageListSearch,

        /// The pin for the first node that this searcher is searching from.
        /// We use this when the active area changes to find the diff between
        /// the top of the new active area and the previous start point
        /// to determine if we need to search more history.
        start_pin: *Pin,

        /// A drained batch covers all starts in its fed pages. This
        /// remembers that frontier while the next batch is still buffered.
        covered: ?*PageList.List.Node = null,
        edit_origin: ?*PageList.List.Node,
        node_revision: u64,
        resize_revision: u64,

        pub fn deinit(self: *HistorySearch, screen: *Screen) void {
            self.searcher.deinit();
            screen.pages.untrackPin(self.start_pin);
        }
    };

    /// Search state machine
    const State = enum {
        /// Currently searching the active area
        active,

        /// Currently searching the history area
        history,

        /// History search is waiting for more data to be fed before
        /// it can progress.
        history_feed,

        /// Search is complete given the current terminal state.
        complete,

        pub fn isComplete(self: State) bool {
            return switch (self) {
                .complete => true,
                else => false,
            };
        }

        pub fn needsFeed(self: State) bool {
            return switch (self) {
                .history_feed => true,

                // Not obvious but complete search states will prune
                // stale history results on feed, and pick up pages
                // prepended below the searched frontier since the last
                // feed (incremental snapshot history restore).
                .complete => true,

                else => false,
            };
        }
    };

    // Initialize a screen search for the given screen and needle.
    pub fn init(
        alloc: Allocator,
        screen: *Screen,
        needle_unowned: []const u8,
    ) Allocator.Error!ScreenSearch {
        var result: ScreenSearch = .{
            .screen = screen,
            .rows = screen.pages.rows,
            .cols = screen.pages.cols,
            .active = try .init(alloc, needle_unowned),
            .history = null,
            .state = .active,
            .active_results = .empty,
            .history_results = .empty,
            .history_revision = screen.pages.node_revision,
        };
        errdefer result.deinit();

        // Update our initial active area state
        try result.reloadActive();

        return result;
    }

    pub fn deinit(self: *ScreenSearch) void {
        self.deinitInternal(true);
    }

    /// Release owned search state after the underlying Screen has already
    /// been destroyed. Tracked pins belonged to that Screen's PageList pool
    /// and were freed with it, so only independently owned memory is freed.
    pub fn deinitScreenInvalid(self: *ScreenSearch) void {
        self.deinitInternal(false);
    }

    fn deinitInternal(self: *ScreenSearch, screen_valid: bool) void {
        const alloc = self.allocator();
        if (self.history) |*h| {
            if (screen_valid) {
                h.deinit(self.screen);
            } else {
                h.searcher.deinitListInvalid();
            }
        }
        if (screen_valid) {
            if (self.selected) |*m| m.deinit(self.screen);
        }
        for (self.active_results.items) |*hl| hl.deinit(alloc);
        self.active_results.deinit(alloc);
        self.clearHistoryResults();
        self.history_results.deinit(alloc);
        self.active.deinit();
    }

    fn allocator(self: *ScreenSearch) Allocator {
        return self.active.window.alloc;
    }

    /// The needle that this search is using.
    pub fn needle(self: *const ScreenSearch) []const u8 {
        assert(self.active.window.direction == .forward);
        return self.active.window.needle;
    }

    /// Reuse the immutable, searched portion of history for a longer prefix.
    /// The caller must hold the terminal lock.
    pub fn extend(self: *ScreenSearch, new_needle: []const u8) Allocator.Error!?ScreenSearch {
        const old = self.needle();
        if (new_needle.len <= old.len or
            !std.ascii.eqlIgnoreCase(old, new_needle[0..old.len])) return null;

        const history = if (self.history) |*h| h else return null;
        const list = &self.screen.pages;
        if (list.node_revision != history.node_revision or
            list.resize_revision != history.resize_revision or
            history.start_pin.garbage or history.searcher.pin.garbage) return null;

        const seam = list.getTopLeft(.active).node;
        if (history.edit_origin != seam or history.start_pin.node != seam) return null;
        const covered = if (self.state == .history_feed)
            history.searcher.pin.node
        else
            history.covered orelse return null;
        if (covered == seam or self.history_results.len > max_edit_candidates) return null;

        // Every new match starts where the old prefix matched. Re-search
        // only pages with candidates, once per page, in newest-first order.
        var candidates: [max_edit_pages]*PageList.List.Node = undefined;
        var count: usize = 0;
        for (0..self.history_results.len) |i| {
            const nodes = self.history_results.atPtr(i).view().chunks.items(.node);
            if (nodes[nodes.len - 1] == seam) continue;
            if (count > 0 and candidates[count - 1] == nodes[0]) continue;
            if (count == candidates.len) return null;
            candidates[count] = nodes[0];
            count += 1;
        }

        // For dense queries, formatting each candidate page and its
        // overlap costs more than a single linear scan.
        if (count > 4) {
            var node = seam.prev.?;
            for (1..count * 4) |_| {
                if (node == covered) return null;
                node = node.prev.?;
            }
        }

        const alloc = self.allocator();
        var replacement: ScreenSearch = try .init(alloc, self.screen, new_needle);
        errdefer replacement.deinit();
        const next_history = &replacement.history.?;
        const window = &next_history.searcher.window;
        const cross_hard = std.mem.indexOfScalar(u8, new_needle, '\n') != null;

        // Re-search matches ending in the mutable seam. Keep just enough
        // older bytes to cross it, and stop at the covered frontier.
        window.skipToSuffix(new_needle.len - 1);
        var rem = new_needle.len - 1;
        var older = seam.prev.?;
        while (rem > 0) : (older = older.prev.?) {
            rem -= (try window.appendEditSuffix(older, list.node_revision, rem, cross_hard)) orelse break;
            if (older == covered) break;
        }
        try replacement.collectEditMatches(window);

        // These matches end strictly before the seam. A fixed-length
        // match has the same ordering by start and by end in the stream.
        for (candidates[0..count]) |node| {
            try window.loadReversePage(node, seam, list.node_revision, cross_hard);
            try replacement.collectEditMatches(window);
        }

        try next_history.searcher.resumeAfter(seam, covered);
        replacement.state = .history_feed;
        return replacement;
    }

    fn collectEditMatches(self: *ScreenSearch, window: *SlidingWindow) Allocator.Error!void {
        const alloc = self.allocator();
        while (window.next()) |hl| {
            var stored = try StoredHighlight.init(alloc, hl);
            errdefer stored.deinit(alloc);
            try self.history_results.pushBack(alloc, stored);
        }
    }

    /// Returns the total number of matches found so far.
    pub fn matchesLen(self: *const ScreenSearch) usize {
        return self.active_results.items.len + self.history_results.len;
    }

    /// Reinitialize cached search state after a screen resize. Reflow can
    /// replace every PageList node, so even flattened highlights that weren't
    /// selected contain invalid node pointers once either dimension changes.
    ///
    /// Returns true when the reset occurred. The replacement search has
    /// already loaded its active area through `init` in that case.
    fn resetIfDimensionsChanged(self: *ScreenSearch) Allocator.Error!bool {
        if (self.screen.pages.rows == self.rows and
            self.screen.pages.cols == self.cols)
        {
            return false;
        }

        const new: ScreenSearch = try .init(
            self.allocator(),
            self.screen,
            self.needle(),
        );

        self.deinit();
        self.* = new;

        assert(self.screen.pages.rows == self.rows);
        assert(self.screen.pages.cols == self.cols);
        return true;
    }

    /// Returns all matches as an owned slice (caller must free).
    /// The chunks borrow storage from the search and are invalidated by
    /// mutations to its results. Matches are ordered newest to oldest.
    pub fn matches(
        self: *ScreenSearch,
        alloc: Allocator,
    ) Allocator.Error![]FlattenedHighlight {
        const active = self.active_results.items;
        const history = &self.history_results;
        const results = try alloc.alloc(FlattenedHighlight, self.matchesLen());

        assert(self.active.window.direction == .forward);
        for (results[0..active.len], 0..) |*dst, i| {
            dst.* = active[active.len - 1 - i].view();
        }
        for (results[active.len..], 0..) |*dst, i| {
            dst.* = history.atPtr(i).view();
        }
        return results;
    }

    /// Search the full screen state. This will block until the search
    /// is complete. For performance, it is recommended to use `tick` and
    /// `feed` to incrementally make progress on the search instead.
    pub fn searchAll(self: *ScreenSearch) Allocator.Error!void {
        while (true) {
            self.tick() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FeedRequired => try self.feed(),
                error.SearchComplete => return,
            };
        }
    }

    pub const TickError = Allocator.Error || error{
        FeedRequired,
        SearchComplete,
    };

    /// Make incremental progress on the search without accessing any
    /// screen state (so no lock is required).
    ///
    /// This will return error.FeedRequired if the search cannot make progress
    /// without being fed more data. In this case, the caller should call
    /// the `feed` function to provide more data to the searcher.
    ///
    /// This will return error.SearchComplete if the search is fully complete.
    /// This is to signal to the caller that it can move to a more efficient
    /// sleep/wait state until there is more work to do (e.g. new data to feed).
    pub fn tick(self: *ScreenSearch) TickError!void {
        switch (self.state) {
            .active => try self.tickActive(),
            .history => try self.tickHistory(),
            .history_feed => return error.FeedRequired,
            .complete => return error.SearchComplete,
        }
    }

    /// Feed more data to the searcher so it can continue searching. This
    /// accesses the screen state, so the caller must hold the necessary locks.
    ///
    /// Feed on a complete screen search will perform some cleanup of
    /// potentially stale history results (pruned) and reclaim some memory.
    ///
    /// If pages were prepended to the PageList since the search completed
    /// (incremental snapshot history restore), the feed picks them up and
    /// the search resumes, since "complete" only ever means caught up with
    /// the PageList as of the last feed.
    pub fn feed(self: *ScreenSearch) Allocator.Error!void {
        // Resize/reflow invalidates every flattened result, not just search
        // state that needs another history feed.
        _ = try self.resetIfDimensionsChanged();

        const history: *PageListSearch = if (self.history) |*h| &h.searcher else {
            // No history to feed, search is complete.
            self.state = .complete;
            return;
        };

        if (self.state == .history_feed) self.history.?.covered = history.pin.node;

        // Future: we may want to feed multiple pages at once here to
        // lower the frequency of lock acquisitions.
        if (!try history.feed()) {
            // No more data to feed, search is complete.
            self.state = .complete;

            // We use this opportunity to also clean up older history
            // results that may be gone due to scrollback pruning, though.
            self.pruneHistory();

            return;
        }

        // Depending on our state handle where feed goes
        switch (self.state) {
            // If we're searching active or history, then feeding doesn't
            // change the state.
            .active, .history => {},

            // Feed goes back to searching history.
            .history_feed => self.state = .history,

            // A complete search had exhausted the PageList as of its last
            // feed, but pages can still be prepended below that afterward
            // (incremental snapshot history restore). The history searcher's
            // tracked pin keeps its node identity through a prepend, so it
            // just discovered those older pages and loaded them. Resume
            // searching history.
            .complete => self.state = .history,
        }
    }

    fn historyResultIsValid(
        list: *const PageList,
        live: ?*const LiveNodes,
        hl: FlattenedHighlight,
    ) bool {
        const chunks = hl.chunks.slice();
        for (chunks.items(.node), chunks.items(.serial)) |node, serial| {
            if (live) |map| {
                if (map.get(node) != serial) return false;
            } else if (!list.nodeIsValid(node, serial)) return false;
        }
        return true;
    }

    /// Clear a stale selected history match without inspecting other results.
    fn validateSelectedHistory(self: *ScreenSearch) void {
        const m = if (self.selected) |*m| m else return;
        const active_len = self.active_results.items.len;
        if (m.idx < active_len) return;

        const list = &self.screen.pages;
        const history_idx = m.idx - active_len;
        if (history_idx < self.history_results.len) {
            if (list.node_revision == self.history_revision and
                history_idx < (self.history_unvalidated_from orelse self.history_results.len))
            {
                return;
            }
            if (historyResultIsValid(list, null, self.history_results.atPtr(history_idx).view())) return;
        }

        m.deinit(self.screen);
        self.selected = null;
    }

    fn pruneHistory(self: *ScreenSearch) void {
        const list = &self.screen.pages;
        const first = if (list.node_revision != self.history_revision)
            0
        else
            self.history_unvalidated_from orelse return;
        self.history_revision = list.node_revision;
        self.history_unvalidated_from = null;

        const history = &self.history_results;
        if (first == history.len) return;

        const alloc = self.allocator();
        var live: LiveNodes = .empty;
        defer live.deinit(alloc);
        const lookup: ?*const LiveNodes = lookup: {
            var node_ = list.pages.first;
            while (node_) |node| : (node_ = node.next) {
                // Even on OOM all stale results must be removed before their
                // coordinates can be tracked.
                live.put(alloc, node, node.serial) catch break :lookup null;
            }
            break :lookup &live;
        };

        const active_len = self.active_results.items.len;
        var write_idx = first;
        for (first..history.len) |read_idx| {
            const hl = history.atPtr(read_idx);
            const valid = historyResultIsValid(list, lookup, hl.view());
            if (self.selected) |*m| {
                if (m.idx == active_len + read_idx) {
                    if (valid) {
                        m.idx = active_len + write_idx;
                    } else {
                        m.deinit(self.screen);
                        self.selected = null;
                    }
                }
            }
            if (valid) {
                if (write_idx != read_idx) history.atPtr(write_idx).* = hl.*;
                write_idx += 1;
            } else {
                hl.deinit(alloc);
            }
        }
        if (write_idx == 0) {
            history.deinit(alloc);
            history.* = .empty;
        } else {
            history.len = write_idx;
        }
    }

    fn clearHistoryResults(self: *ScreenSearch) void {
        const history = &self.history_results;
        const alloc = self.allocator();
        for (0..history.len) |i| history.atPtr(i).deinit(alloc);
        history.len = 0;
        history.head = 0;
        self.history_unvalidated_from = null;
    }

    fn tickActive(self: *ScreenSearch) Allocator.Error!void {
        // For the active area, we consume the entire search in one go
        // because the active area is generally small.
        const alloc = self.allocator();
        while (self.active.next()) |hl| {
            // If this fails, then we miss a result since `active.next()`
            // moves forward and prunes data. In the future, we may want
            // to have some more robust error handling but the only
            // scenario this would fail is OOM and we're probably in
            // deeper trouble at that point anyways.
            var stored = try StoredHighlight.init(alloc, hl);
            errdefer stored.deinit(alloc);
            try self.active_results.append(alloc, stored);
        }

        // We've consumed the entire active area, move to history.
        self.state = .history;
    }

    fn tickHistory(self: *ScreenSearch) Allocator.Error!void {
        const history: *HistorySearch = if (self.history) |*h| h else {
            // No history to search, we're done.
            self.state = .complete;
            return;
        };

        // Try to consume all the loaded matches in one go, because
        // the search is generally fast for loaded data.
        const alloc = self.allocator();
        errdefer history.edit_origin = null;
        while (history.searcher.next()) |hl| {
            // Ignore selections that are found within the starting
            // node since those are covered by the active area search.
            if (hl.chunks.items(.node)[0] == history.start_pin.node) continue;

            // Same note as tickActive for error handling.
            var stored = try StoredHighlight.init(alloc, hl);
            errdefer stored.deinit(alloc);
            const idx = self.history_results.len;
            try self.history_results.pushBack(alloc, stored);
            if (self.history_unvalidated_from == null and
                history.searcher.window.match_revision < self.history_revision)
            {
                self.history_unvalidated_from = idx;
            }

            // Since history only appends to our results in reverse order,
            // we don't need to update any selected match state. The index
            // and prior results are unaffected.
        }

        // We need to be fed more data.
        self.state = .history_feed;
    }

    /// Reload the active area because it has changed.
    ///
    /// Since it is very fast, this will also do the full active area
    /// search again, too. This avoids any complexity around the search
    /// state machine.
    ///
    /// The caller must hold the necessary locks to access the screen state.
    pub fn reloadActive(self: *ScreenSearch) Allocator.Error!void {
        // This check must precede all inspection of cached highlights and
        // searchers: column reflow may have freed every node they reference.
        if (try self.resetIfDimensionsChanged()) return;

        // reloadActive only inspects the selected history result, so validate
        // that result without scanning every cached match on this hot path.
        self.validateSelectedHistory();

        const tw = reloadActive_tw;

        // If our selection pin became garbage it means we scrolled off
        // the end. Clear our selection and on exit of this function,
        // try to select the last match.
        const select_prev: bool = select_prev: {
            const m = if (self.selected) |*m| m else break :select_prev false;
            if (!m.highlight.start.garbage and
                !m.highlight.end.garbage) break :select_prev false;

            m.deinit(self.screen);
            self.selected = null;
            break :select_prev true;
        };
        defer if (select_prev) {
            _ = self.select(.prev) catch |err| {
                log.info("reload failed to reset search selection err={}", .{err});
            };
        };

        const alloc = self.allocator();
        const list: *PageList = &self.screen.pages;
        if (try self.active.update(list)) |history_node| history: {
            // We need to account for any active area growth that would
            // cause new pages to move into our history. If there are new
            // pages then we need to re-search the pages and add it to
            // our history results.

            // If our screen has no scrollback then we have no history.
            if (self.screen.no_scrollback) {
                assert(self.history == null);
                break :history;
            }

            const history_: ?*HistorySearch = if (self.history) |*h| state: {
                // If our start pin became garbage, it means we pruned all
                // the way up through it, so we have no history anymore.
                // Reset our history state.
                if (h.start_pin.garbage) {
                    h.deinit(self.screen);
                    self.history = null;
                    self.clearHistoryResults();
                    break :state null;
                }

                break :state h;
            } else null;

            const history = history_ orelse {
                // No history search yet, but we now have history. So let's
                // initialize.

                var search: PageListSearch = try .init(
                    alloc,
                    self.needle(),
                    list,
                    history_node,
                );
                errdefer search.deinit();

                const pin = try list.trackPin(.{ .node = history_node });
                errdefer list.untrackPin(pin);

                self.history = .{
                    .searcher = search,
                    .start_pin = pin,
                    .edit_origin = history_node,
                    .node_revision = list.node_revision,
                    .resize_revision = list.resize_revision,
                };

                // We don't need to update any history since we had no history
                // before, so we can break out of the whole conditional.
                break :history;
            };

            if (history.start_pin.node == history_node) {
                // No change in the starting node, we're done.
                break :history;
            }

            // Search forward from the prior boundary. Prepending each hit
            // puts the new history results in newest-first order.
            var window: SlidingWindow = try .init(
                alloc,
                .forward,
                self.needle(),
            );
            defer window.deinit();
            while (true) {
                _ = try window.append(history.start_pin.node);
                if (history.start_pin.node == history_node) break;
                const next = history.start_pin.node.next orelse break;
                history.start_pin.node = next;
            }
            assert(history.start_pin.node == history_node);

            var added_len: usize = 0;
            errdefer for (0..added_len) |_| {
                var removed = self.history_results.popFront().?;
                removed.deinit(alloc);
            };
            while (window.next()) |hl| {
                if (hl.chunks.items(.node)[0] == history_node) continue;

                var stored = try StoredHighlight.init(alloc, hl);
                errdefer stored.deinit(alloc);
                try tw.check(.history_append_new);
                try self.history_results.pushFront(alloc, stored);
                added_len += 1;
            }
            if (added_len == 0) break :history;
            if (self.history_unvalidated_from) |*first| first.* += added_len;

            // If our prior selection was in the history area, update
            // the offset.
            if (self.selected) |*m| selected: {
                const active_len = self.active_results.items.len;
                if (m.idx < active_len) break :selected;
                m.idx += added_len;

                // Moving the idx should not change our targeted result
                // since the history is immutable.
                if (comptime std.debug.runtime_safety) {
                    const hl = self.history_results.atPtr(m.idx - active_len).view();
                    assert(m.highlight.start.eql(hl.startPin()));
                }
            }
        } else {
            // No history node means we have no history
            if (self.history) |*h| {
                h.deinit(self.screen);
                self.history = null;
                self.clearHistoryResults();
            }

            // If we have a selection in the history area, we need to
            // move it to the end of the active area.
            if (self.selected) |*m| selected: {
                const active_len = self.active_results.items.len;
                if (m.idx < active_len) break :selected;
                m.deinit(self.screen);
                self.selected = null;
                _ = self.select(.prev) catch |err| {
                    log.info("reload failed to reset search selection err={}", .{err});
                };
            }
        }

        // Figure out if we need to fixup our selection later because
        // it was in the active area.
        const old_active_len = self.active_results.items.len;
        const old_selection_idx: ?usize = if (self.selected) |m| m.idx else null;
        errdefer if (old_selection_idx != null and
            old_selection_idx.? < old_active_len)
        {
            // This is the error scenario. If something fails below,
            // our active area is probably gone, so we just go back
            // to the first result because our selection can't be trusted.
            if (self.selected) |*m| {
                m.deinit(self.screen);
                self.selected = null;
                _ = self.select(.next) catch |err| {
                    log.info("reload failed to reset search selection err={}", .{err});
                };
            }
        };

        // Reset our active search results and search again.
        for (self.active_results.items) |*hl| hl.deinit(alloc);
        self.active_results.clearRetainingCapacity();
        switch (self.state) {
            // If we're in the active state we run a normal tick so
            // we can move into a better state.
            .active => try self.tickActive(),

            // Otherwise, just tick it and move back to whatever state
            // we were in.
            else => {
                const old_state = self.state;
                defer self.state = old_state;
                try self.tickActive();
            },
        }

        // If we have no scrollback, we need to prune any active results
        // that aren't in the actual active area. We only do this for the
        // no scrollback scenario because with scrollback we actually
        // rely on our active search searching by page to find history
        // items as well. This is all related to the fact that PageList
        // scrollback limits are discrete by page size except we special
        // case zero.
        if (self.screen.no_scrollback and
            self.active_results.items.len > 0)
        active_prune: {
            const items = self.active_results.items;
            const tl = self.screen.pages.getTopLeft(.active);
            for (0.., items) |i, *hl| {
                if (!tl.before(hl.view().endPin())) {
                    // Deinit because its going to be pruned no matter
                    // what at some point for not being in the active area.
                    hl.deinit(alloc);
                    continue;
                }

                // In the active area! Since our results are sorted
                // that means everything after this is also in the active
                // area, so we prune up to this i.
                if (i > 0) self.active_results.replaceRangeAssumeCapacity(
                    0,
                    i,
                    &.{},
                );

                break :active_prune;
            }

            // None are in the active area...
            self.active_results.clearRetainingCapacity();
        }

        // Now we have to fixup our selection if we had one.
        fixup: {
            const old_idx = old_selection_idx orelse break :fixup;
            const m = if (self.selected) |*m| m else break :fixup;

            // If our old selection wasn't in the active area, then we
            // need to fix up our offsets.
            if (old_idx >= old_active_len) {
                m.idx -= old_active_len;
                m.idx += self.active_results.items.len;
                break :fixup;
            }

            // We search for the matching highlight in the new active results.
            for (0.., self.active_results.items) |i, *hl| {
                const untracked = hl.view().untracked();
                if (m.highlight.start.eql(untracked.start) and
                    m.highlight.end.eql(untracked.end))
                {
                    // Found it! Update our index.
                    m.idx = self.active_results.items.len - 1 - i;
                    break :fixup;
                }
            }

            // No match, just go back to the first match.
            m.deinit(self.screen);
            self.selected = null;
            _ = self.select(.next) catch |err| {
                log.info("reload failed to reset search selection err={}", .{err});
            };
        }
    }

    /// Return the match at the given index in newest-to-oldest order
    /// (0 = most recent match). Returns null if the index is out of
    /// range.
    ///
    /// The chunks are borrowed until the next mutation of the results.
    /// This does not require read/write access to the underlying screen.
    pub fn matchAt(self: *const ScreenSearch, idx: usize) ?FlattenedHighlight {
        const active = self.active_results.items;
        if (idx < active.len) return active[active.len - 1 - idx].view();

        const history_idx = idx - active.len;
        const history = &self.history_results;
        return if (history_idx < history.len) history.atPtr(history_idx).view() else null;
    }

    /// Return the selected match.
    ///
    /// This does not require read/write access to the underlying screen.
    pub fn selectedMatch(self: *const ScreenSearch) ?FlattenedHighlight {
        const sel = self.selected orelse return null;
        return self.matchAt(sel.idx);
    }

    pub const Select = enum {
        /// Next selection, in reverse order (newest to oldest), wrapping.
        next,

        /// Prev selection, in forward order (oldest to newest), wrapping.
        prev,
    };

    /// Select the next or previous search result. This requires read/write
    /// access to the underlying screen, since we utilize tracked pins to
    /// ensure our selection sticks with contents changing.
    pub fn select(self: *ScreenSearch, to: Select) Allocator.Error!bool {
        // A resize can replace any page node, including nodes retained by
        // flattened history results. Reset before reloadActive or tracking a
        // selected result so no pre-resize pointer is ever dereferenced.
        _ = try self.resetIfDimensionsChanged();

        // Reload validates the selected history result before inspecting its
        // cached coordinates. Prune the remaining results afterward so every
        // candidate is valid before selection tracks it.
        try self.reloadActive();
        self.pruneHistory();

        const len = self.matchesLen();
        if (len == 0) return false;

        const idx = if (self.selected) |m| switch (to) {
            .next => if (m.idx + 1 >= len) 0 else m.idx + 1,
            .prev => if (m.idx == 0) len - 1 else m.idx - 1,
        } else switch (to) {
            .next => 0,
            .prev => len - 1,
        };
        const hl = self.matchAt(idx).?;
        const tracked = try hl.untracked().track(self.screen);
        if (self.selected) |*m| m.deinit(self.screen);
        self.selected = .{ .idx = idx, .highlight = tracked };
        return true;
    }
};

fn prependSearchRow(list: *PageList, text: []const u8, wrap: bool) !void {
    var allocation = try list.allocatePage(.{ .cols = list.cols, .rows = 1 });
    defer allocation.deinit();
    const page = allocation.page();
    page.size.rows = 1;
    const row = page.getRow(0);
    row.wrap = wrap;
    row.blank = false;
    const cells = page.getCells(row);
    for (text, cells[0..text.len]) |c, *cell| cell.* = .init(c);
    try allocation.finalize(.prepend, .{});
}

fn expectSameScreenMatches(cold: *const ScreenSearch, incremental: *const ScreenSearch) !void {
    try testing.expectEqual(cold.matchesLen(), incremental.matchesLen());
    for (0..cold.matchesLen()) |i| {
        const a = cold.matchAt(i).?;
        const b = incremental.matchAt(i).?;
        try testing.expectEqual(a.top_x, b.top_x);
        try testing.expectEqual(a.bot_x, b.bot_x);
        try testing.expectEqual(a.chunks.len, b.chunks.len);
        for (0..a.chunks.len) |j| try testing.expectEqual(a.chunks.get(j), b.chunks.get(j));
    }
}

test "extending a search uses covered history and searches both seams" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 8,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("xxxx\r\nABaBAx");

    const screen = t.screens.active;
    const list = &screen.pages;
    try prependSearchRow(list, "aBA-AB", true);
    try prependSearchRow(list, "ttABAB", true);
    try prependSearchRow(list, "ABaBAX", false);

    var old: ScreenSearch = try .init(alloc, screen, "ab");
    defer old.deinit();
    try old.tick();
    try old.feed();
    try old.tick();
    // The last feed has loaded a page that the old query hasn't searched.
    try old.feed();
    try testing.expect(try old.select(.next));

    stream.nextSlice("\x1b[HaBAx");
    var incremental = (try old.extend("aBaBA")) orelse return error.TestUnexpectedResult;
    defer incremental.deinit();
    try incremental.searchAll();

    var cold: ScreenSearch = try .init(alloc, screen, "aBaBA");
    defer cold.deinit();
    try cold.searchAll();
    try testing.expect(cold.history_results.len >= 3);
    try expectSameScreenMatches(&cold, &incremental);
    try testing.expect(incremental.selected == null);

    // Another edit can reuse the resulting coverage, including the tail.
    var longer = (try incremental.extend("abABax")) orelse return error.TestUnexpectedResult;
    defer longer.deinit();
    try longer.searchAll();
    var cold_longer: ScreenSearch = try .init(alloc, screen, "abABax");
    defer cold_longer.deinit();
    try cold_longer.searchAll();
    try expectSameScreenMatches(&cold_longer, &longer);

    var old_line: ScreenSearch = try .init(alloc, screen, "ax");
    defer old_line.deinit();
    try old_line.searchAll();

    var across_line = (try old_line.extend("ax\ntt")) orelse return error.TestUnexpectedResult;
    defer across_line.deinit();
    try across_line.searchAll();

    var cold_line: ScreenSearch = try .init(alloc, screen, "ax\ntt");
    defer cold_line.deinit();
    try cold_line.searchAll();
    try testing.expectEqual(1, cold_line.history_results.len);
    try expectSameScreenMatches(&cold_line, &across_line);
}

test "extending after a resize round trip searches newly hidden text" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 8,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("first\r\nlast");

    const screen = t.screens.active;
    const list = &screen.pages;
    try prependSearchRow(list, "bit", false);

    var old: ScreenSearch = try .init(alloc, screen, "ab");
    defer old.deinit();
    try old.searchAll();
    try testing.expectEqual(0, old.matchesLen());

    const revision = list.node_revision;
    try list.resize(.{ .rows = 3 });
    const top = list.getTopLeft(.active);
    const page = top.node.page();
    for ("abc", 0..) |c, x| page.getRowAndCell(@intCast(x), top.y).cell.* = .init(c);
    try list.resize(.{ .rows = 2 });
    try testing.expectEqual(revision, list.node_revision);
    try testing.expect((try old.extend("abc")) == null);

    var cold: ScreenSearch = try .init(alloc, screen, "abc");
    defer cold.deinit();
    try cold.searchAll();
    try testing.expectEqual(1, cold.matchesLen());
}

test "simple search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(2, search.active_results.items.len);
    // We don't test history results since there is overlap

    // Get all matches
    const matches = try search.matches(alloc);
    defer alloc.free(matches);
    try testing.expectEqual(2, matches.len);

    {
        const sel = matches[0].untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
    {
        const sel = matches[1].untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "simple search with history" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    s.nextSlice("Fizz\r\n");
    while (list.totalPages() < 3) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("hello.");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(0, search.active_results.items.len);

    // Get all matches
    const matches = try search.matches(alloc);
    defer alloc.free(matches);
    try testing.expectEqual(1, matches.len);

    {
        const sel = matches[0].untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "reload active with history change" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\n");

    // Start up our search which will populate our initial active area.
    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    {
        const matches = try search.matches(alloc);
        defer alloc.free(matches);
        try testing.expectEqual(1, matches.len);
    }

    // Grow into two pages so our history pin will move.
    while (list.totalPages() < 2) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("2Fizz");

    // Active area changed so reload
    try search.reloadActive();
    try search.searchAll();

    // Get all matches
    {
        const matches = try search.matches(alloc);
        defer alloc.free(matches);
        try testing.expectEqual(2, matches.len);
        {
            const sel = matches[1].untracked();
            try testing.expectEqual(point.Point{ .screen = .{
                .x = 0,
                .y = 0,
            } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
            try testing.expectEqual(point.Point{ .screen = .{
                .x = 3,
                .y = 0,
            } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
        }
        {
            const sel = matches[0].untracked();
            try testing.expectEqual(point.Point{ .active = .{
                .x = 1,
                .y = 1,
            } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
            try testing.expectEqual(point.Point{ .active = .{
                .x = 4,
                .y = 1,
            } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
        }
    }

    // Reset the screen which will make our pin garbage.
    t.fullReset();
    s.nextSlice("WeFizzing");
    try search.reloadActive();
    try search.searchAll();

    {
        const matches = try search.matches(alloc);
        defer alloc.free(matches);
        try testing.expectEqual(1, matches.len);
        {
            const sel = matches[0].untracked();
            try testing.expectEqual(point.Point{ .active = .{
                .x = 2,
                .y = 0,
            } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
            try testing.expectEqual(point.Point{ .active = .{
                .x = 5,
                .y = 0,
            } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
        }
    }
}

test "active change contents" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fuzz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.active_results.items.len);

    // Erase the screen, move our cursor to the top, and change contents.
    s.nextSlice("\x1b[2J\x1b[H"); // Clear screen and move home
    s.nextSlice("Bang\r\nFizz\r\nHello!");

    try search.reloadActive();
    try search.searchAll();
    try testing.expectEqual(1, search.active_results.items.len);

    // Get all matches
    const matches = try search.matches(alloc);
    defer alloc.free(matches);
    try testing.expectEqual(1, matches.len);

    {
        const sel = matches[0].untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "select next" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();

    // Initially no selection
    try testing.expect(search.selectedMatch() == null);

    // Select our next match (first)
    try search.searchAll();
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Next match
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Next match (wrap)
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "select after resize resets stale flattened results" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 3,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);

    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("Fizz\r\nBuzz");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expect(try search.select(.next));
    try testing.expect(search.selectedMatch() != null);
    try testing.expectEqual(@as(size.CellCountInt, 10), search.cols);

    // Column reflow replaces the nodes referenced by the cached flattened
    // active result. select() calls reloadActive(), so dimension invalidation
    // must run before either path dereferences those old nodes.
    try t.screens.active.pages.resize(.{ .cols = 5 });
    try testing.expectEqual(@as(size.CellCountInt, 10), search.cols);

    try testing.expect(try search.select(.next));
    try testing.expectEqual(@as(size.CellCountInt, 5), search.cols);

    const selected = search.selectedMatch().?.untracked();
    try testing.expectEqual(@as(size.CellCountInt, 5), selected.start.node.cols());
    try testing.expectEqual(@as(size.CellCountInt, 5), selected.end.node.cols());
}

test "select in active changes contents completely" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 5 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    _ = try search.select(.next);
    _ = try search.select(.next);
    {
        // Initial selection is the first fizz
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Erase the screen, move our cursor to the top, and change contents.
    s.nextSlice("\x1b[2J\x1b[H"); // Clear screen and move home
    s.nextSlice("Fuzz\r\nFizz\r\nHello!");

    try search.reloadActive();
    {
        // Our selection should move to the first
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Erase the screen, redraw with same contents.
    s.nextSlice("\x1b[2J\x1b[H"); // Clear screen and move home
    s.nextSlice("Fuzz\r\nFizz\r\nFizz");

    try search.reloadActive();
    {
        // Our selection should not move to the first
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "select into history" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    s.nextSlice("Fizz\r\n");
    while (list.totalPages() < 3) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("hello.");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();

    // Get all matches
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Erase the screen, redraw with same contents.
    s.nextSlice("\x1b[2J\x1b[H"); // Clear screen and move home
    s.nextSlice("yo yo");

    try search.reloadActive();
    {
        // Our selection should not move since the history is still active.
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Create some new history by adding more lines.
    s.nextSlice("\r\nfizz\r\nfizz\r\nfizz"); // Clear screen and move home
    try search.reloadActive();
    {
        // Our selection should not move since the history is still not
        // pruned.
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "select prev" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();

    // Initially no selection
    try testing.expect(search.selectedMatch() == null);

    // Select prev (oldest first)
    try search.searchAll();
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Prev match (towards newest)
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Prev match (wrap)
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }
}

test "select prev then next" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();

    // Select next (newest first)
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
    }

    // Select next (older)
    _ = try search.select(.next);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
    }

    // Select prev (back to newer)
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
    }
}

test "select prev with history" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    s.nextSlice("Fizz\r\n");
    while (list.totalPages() < 3) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("Fizz.");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();

    // Select prev (oldest first, should be in history)
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.start).?);
        try testing.expectEqual(point.Point{ .screen = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.screen, sel.end).?);
    }

    // Select prev (towards newer, should move to active area)
    _ = try search.select(.prev);
    {
        const sel = search.selectedMatch().?.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
}

test "select prev wraps when all matches are in history" {
    // Regression test: when every match is in scrollback (the active area
    // has none, so active_len == 0), selecting prev from index 0 must wrap
    // to the last result without underflowing `active_len - 1`.
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    // Put the only match in scrollback, then scroll the active area to all
    // blank lines so it contains no match (active_len == 0, history_len == 1).
    s.nextSlice("Fizz\r\n");
    while (list.totalPages() < 3) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(0, search.active_results.items.len);

    // Select the first match (idx 0), then wrap backwards. This must not
    // panic and must keep a valid selection.
    _ = try search.select(.next);
    _ = try search.select(.prev);
    try testing.expect(search.selectedMatch() != null);
}

test "select after all matches disappear drops the selection" {
    // The wrap arithmetic in selectPrev (active_len + history_len - 1) would
    // underflow if a selection were ever live while both result lists are
    // empty. This guards the invariant that makes that unreachable: when a
    // reload/prune empties the results, the selection is dropped, so the next
    // select() hits the "no matches" guard instead of the wrap arithmetic.
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 2 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.active_results.items.len);

    // Take a selection, then overwrite the only match so a reload finds none
    // (active and history both empty).
    _ = try search.select(.next);
    try testing.expect(search.selectedMatch() != null);
    s.nextSlice("\x1b[1;1H    ");

    // Must not underflow; the selection is dropped and nothing is selected.
    _ = try search.select(.prev);
    try testing.expect(search.selectedMatch() == null);
    try testing.expectEqual(0, search.active_results.items.len);
    try testing.expectEqual(0, search.history_results.len);
}

test "select after partial history erase drops a pruned selection" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    stream.nextSlice("error\r\n");
    const first = list.pages.first.?;
    while (list.totalPages() < 3) stream.nextSlice("\r\n");
    const first_rows = first.rows();

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(0, search.active_results.items.len);
    try testing.expectEqual(1, search.history_results.len);
    try testing.expect(try search.select(.next));

    list.eraseHistory(.{ .history = .{ .y = first_rows - 1 } });
    try testing.expect(search.selected.?.highlight.start.garbage);

    try testing.expect(!try search.select(.next));
    try testing.expect(search.selected == null);
}

test "select after history compaction ignores replaced results" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    stream.nextSlice("error\r\n");
    const first = list.pages.first.?;
    while (list.totalPages() < 3) stream.nextSlice("\r\n");
    try list.split(.{
        .node = first,
        .y = first.rows() / 2,
        .x = 0,
    });

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.history_results.len);

    const replacement = (try list.compact(first)).?;
    try testing.expect(replacement != first);

    try testing.expect(!try search.select(.next));
    try testing.expect(search.selected == null);
}

test "select after partial history page erase ignores shifted results" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    const first = list.pages.first.?;
    while (first.rows() < first.capacity().rows) stream.nextSlice("\r\n");
    stream.nextSlice("error");
    for (0..list.rows + 1) |_| stream.nextSlice("\r\n");
    try testing.expect(first != list.pages.last.?);

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(0, search.active_results.items.len);
    try testing.expectEqual(1, search.history_results.len);

    const old_rows = first.rows();
    list.eraseHistory(.{ .history = .{ .y = 0 } });
    try testing.expectEqual(old_rows - 1, first.rows());

    try testing.expect(!try search.select(.next));
    try testing.expect(search.selected == null);
}

test "history compaction agrees with per-match validation" {
    const alloc = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x7b12_e7a3);
    const random = prng.random();

    for (0..24) |trial| {
        var t: Terminal = try .init(testing.io, alloc, .{
            .cols = 10,
            .rows = 2,
            .max_scrollback_bytes = std.math.maxInt(usize),
        });
        defer t.deinit(alloc);
        const screen = t.screens.active;
        const list = &screen.pages;
        for (0..4) |_| {
            var allocation = try list.allocatePage(.{ .cols = 10, .rows = 3 });
            defer allocation.deinit();
            const page = allocation.page();
            page.size.rows = 3;
            for ("baba", 0..) |c, x| {
                page.getRowAndCell(x, 0).cell.* = .init(if (random.boolean()) c else std.ascii.toUpper(c));
            }
            for ("xxxxxxxxxa", 0..) |c, x| page.getRowAndCell(x, 2).cell.* = .init(c);
            page.getRow(2).wrap = true;
            list.pages.first.?.page().getRow(0).wrap_continuation = true;
            try allocation.finalize(.prepend, .{});
        }

        var failing: testing.FailingAllocator = .init(alloc, .{});
        var search: ScreenSearch = try .init(failing.allocator(), screen, "ab");
        defer search.deinit();
        try search.searchAll();

        // Stage older entries at the back before prepending newer ones.
        // This preserves the match order and wraps the deque's storage.
        {
            const history = &search.history_results;
            var wrapped = try @TypeOf(search.history_results).initCapacity(failing.allocator(), history.len);
            const middle = history.len / 2;
            for (middle..history.len) |i| wrapped.pushBackAssumeCapacity(history.at(i));
            for (0..middle) |i| wrapped.pushFrontAssumeCapacity(history.at(middle - 1 - i));
            history.deinit(failing.allocator());
            history.* = wrapped;
        }

        var expected: std.ArrayList(FlattenedHighlight) = .empty;
        defer {
            for (expected.items) |*hl| hl.deinit(alloc);
            expected.deinit(alloc);
        }
        try expected.ensureTotalCapacity(alloc, search.history_results.len);
        for (0..search.history_results.len) |i| {
            expected.appendAssumeCapacity(try search.history_results.atPtr(i).view().clone(alloc));
        }

        const active_len = search.active_results.items.len;
        const selected_idx = active_len + random.uintLessThan(usize, expected.items.len);
        search.selected = .{
            .idx = selected_idx,
            .highlight = try search.matchAt(selected_idx).?.untracked().track(screen),
        };
        var expected_idx: ?usize = selected_idx;

        const oldest = list.pages.first.?;
        const interior = oldest.next.?;
        switch (trial % 6) {
            0 => list.eraseHistory(.{ .history = .{ .y = 0 } }),
            1 => list.eraseHistory(.{ .history = .{ .y = 3 } }),
            2 => try list.split(.{ .node = interior, .x = 0, .y = 0 }),
            3 => _ = try list.compact(interior),
            4 => try list.resize(.{ .cols = 8, .rows = 2 }),
            5 => list.reset(),
            else => unreachable,
        }

        // The oracle checks every captured chunk against the linked list
        // and removes stale results individually.
        var i: usize = 0;
        while (i < expected.items.len) {
            const chunks = expected.items[i].chunks.slice();
            const valid = valid: {
                for (chunks.items(.node), chunks.items(.serial)) |node, serial| {
                    if (!list.nodeIsValid(node, serial)) break :valid false;
                }
                break :valid true;
            };
            if (valid) {
                i += 1;
                continue;
            }
            var removed = expected.orderedRemove(i);
            removed.deinit(alloc);
            if (expected_idx) |idx| {
                if (idx == active_len + i) {
                    expected_idx = null;
                } else if (idx > active_len + i) {
                    expected_idx = idx - 1;
                }
            }
        }

        // Also exercise per-chunk validation when the table cannot allocate.
        if (trial % 2 == 0) failing.fail_index = failing.alloc_index;
        search.pruneHistory();
        try testing.expectEqual(expected_idx, if (search.selected) |m| m.idx else null);
        try testing.expectEqual(expected.items.len, search.history_results.len);
        for (expected.items, 0..) |want, idx| {
            const got = search.matchAt(active_len + idx).?;
            try testing.expect(want.untracked().eql(got.untracked()));
            try testing.expectEqual(want.chunks.len, got.chunks.len);
            for (0..want.chunks.len) |j| try testing.expectEqual(want.chunks.get(j), got.chunks.get(j));
        }
    }
}

test "prune catches stale matches emitted from a previously fed page" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list = &t.screens.active.pages;
    {
        var allocation = try list.allocatePage(.{ .cols = 10, .rows = 1 });
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = 1;
        for ("Fizz", 0..) |c, x| page.getRowAndCell(x, 0).cell.* = .init(c);
        try allocation.finalize(.prepend, .{});
    }

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.tick();
    try search.feed();

    list.invalidateNodeLayout(list.pages.first.?);
    search.pruneHistory();
    try search.tick();
    try testing.expectEqual(1, search.matchesLen());

    // The match was found after the last prune, not after another mutation.
    try search.feed();
    try testing.expectEqual(0, search.matchesLen());
}

test "reload defers pruning unselected history results" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    const first = list.pages.first.?;
    while (first.rows() < first.capacity().rows) stream.nextSlice("\r\n");
    stream.nextSlice("error");
    for (0..list.rows + 1) |_| stream.nextSlice("\r\n");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.history_results.len);

    list.eraseHistory(.{ .history = .{ .y = 0 } });

    // Routine active refreshes don't inspect unselected history results.
    try search.reloadActive();
    try testing.expectEqual(1, search.history_results.len);

    // Selection prunes every candidate before attempting to track it.
    try testing.expect(!try search.select(.next));
    try testing.expectEqual(0, search.history_results.len);
}

test "reload after partial history page erase drops shifted selection first" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    const first = list.pages.first.?;
    while (first.rows() < first.capacity().rows) stream.nextSlice("\r\n");
    stream.nextSlice("error");
    for (0..list.rows + 1) |_| stream.nextSlice("\r\n");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expect(try search.select(.next));
    try testing.expect(search.selected != null);

    list.eraseHistory(.{ .history = .{ .y = 0 } });

    // Advance the active boundary into another node and add matches so
    // reloadActive updates the history result offsets. It must discard the
    // stale selected result before comparing any of its captured coordinates.
    const active_node = list.getTopLeft(.active).node;
    while (list.getTopLeft(.active).node == active_node) {
        stream.nextSlice("error\r\n");
    }

    try search.reloadActive();
    try testing.expect(search.selected == null);
}

test "select after history page split ignores moved results" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var stream = t.vtStream();
    defer stream.deinit();

    const first = list.pages.first.?;
    while (first.rows() < first.capacity().rows) stream.nextSlice("\r\n");
    stream.nextSlice("error");
    for (0..list.rows + 1) |_| stream.nextSlice("\r\n");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.history_results.len);

    try list.split(.{
        .node = first,
        .y = first.rows() / 2,
        .x = 0,
    });

    try testing.expect(!try search.select(.next));
    try testing.expect(search.selected == null);
}

test "screen search no scrollback has no history" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = 0,
    });
    defer t.deinit(alloc);

    // Alt screen has no scrollback
    _ = try t.switchScreen(.alternate);

    var s = t.vtStream();
    defer s.deinit();

    // This will probably stop working at some point and we'll have
    // no way to test it using public APIs, but at the time of writing
    // this test, CSI 22 J (scroll complete) pushes into scrollback
    // with alt screen.
    s.nextSlice("Fizz\r\n");
    s.nextSlice("\x1b[22J");
    s.nextSlice("hello.");

    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(0, search.active_results.items.len);

    // Get all matches
    const matches = try search.matches(alloc);
    defer alloc.free(matches);
    try testing.expectEqual(0, matches.len);
}

test "reloadActive rolls back partial history promotion" {
    // This test verifies that when reloadActive fails inside the loop
    // (after some items have been appended), all FlattenedHighlight items
    // are properly cleaned up.
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    // Write multiple "Fizz" matches that will end up in history.
    // We need enough content to push "Fizz" entries into scrollback.
    s.nextSlice("Fizz\r\nFizz\r\n");
    while (list.totalPages() < 3) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("Fizz.");

    // Complete initial search
    var search: ScreenSearch = try .init(alloc, t.screens.active, "Fizz");
    defer search.deinit();
    try search.searchAll();

    // Now trigger reloadActive by adding more content that changes the
    // active/history boundary. First add more "Fizz" entries to history.
    s.nextSlice("\r\nFizz\r\nFizz\r\n");
    while (list.totalPages() < 4) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");

    const prior_len = search.history_results.len;
    const tw = reloadActive_tw;
    defer tw.end(.reset) catch unreachable;
    tw.errorAfter(.history_append_new, error.OutOfMemory, 1);
    try testing.expectError(error.OutOfMemory, search.select(.next));
    try testing.expectEqual(prior_len, search.history_results.len);
}

test "select after clearing scrollback" {
    // Regression test for: https://github.com/ghostty-org/ghostty/issues/11957
    // After clearing scrollback (CSI 3J), selecting next/prev should not crash.
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    // Write enough content to push matches into scrollback history.
    s.nextSlice("error\r\n");
    while (list.totalPages() < 3) s.nextSlice("error\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("error.");

    // Start search and find all matches.
    var search: ScreenSearch = try .init(alloc, t.screens.active, "error");
    defer search.deinit();
    try search.searchAll();

    // Should have matches in both history and active areas.
    try testing.expect(search.history_results.len > 0);
    try testing.expect(search.active_results.items.len > 0);

    // Select a match first (so we have a selection).
    _ = try search.select(.next);
    try testing.expect(search.selected != null);

    // Clear scrollback (equivalent to CSI 3J / Cmd+K erasing scrollback).
    t.eraseDisplay(.scrollback, false);

    // Selecting next/prev after clearing scrollback should not crash.
    // Before the fix, this would hit an assertion in trackPin because
    // the FlattenedHighlight contained dangling node pointers.
    _ = try search.select(.next);
    _ = try search.select(.prev);
}

test "feed after complete discovers prepended history pages" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 2,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);
    const list: *PageList = &t.screens.active.pages;

    var s = t.vtStream();
    defer s.deinit();

    // The screen begins with the tail of the needle so a restored page which
    // soft-wraps into it can complete a match across the restore boundary.
    s.nextSlice("st\r\nTest\r\n");
    while (list.totalPages() < 2) s.nextSlice("\r\n");
    for (0..list.rows) |_| s.nextSlice("\r\n");
    s.nextSlice("Test");
    const old_first = list.pages.first.?;

    // Search to completion, then select the oldest match so we can verify
    // that restored (older) results never move an existing selection.
    var search: ScreenSearch = try .init(alloc, t.screens.active, "Test");
    defer search.deinit();
    try search.searchAll();
    try testing.expect(search.state.isComplete());
    try testing.expectEqual(1, search.active_results.items.len);
    try testing.expectEqual(1, search.history_results.len);
    try testing.expect(try search.select(.prev));
    const selected_idx = search.selected.?.idx;
    try testing.expectEqual(1, selected_idx);
    const selected_before = search.selectedMatch().?.untracked();
    try testing.expectEqual(old_first, selected_before.start.node);

    // Restore the newest history page: a full match on its first row and a
    // soft-wrapped last row ending in "Te" which joins the screen's "st".
    {
        var allocation = try list.allocatePage(.{ .cols = 10, .rows = 2 });
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = 2;
        for ("Test", 0..) |c, x| page.getRowAndCell(x, 0).cell.* = .init(c);
        for ("xxxxxxxxTe", 0..) |c, x| page.getRowAndCell(x, 1).cell.* = .init(c);
        page.getRow(1).wrap = true;
        old_first.page().getRow(0).wrap_continuation = true;
        try allocation.finalize(.prepend, .{});
    }
    const newest = list.pages.first.?;

    // The completed search is fed like any periodic refresh. It must pick
    // the page up and go back to searching rather than staying complete.
    try search.feed();
    try testing.expect(!search.state.isComplete());
    try search.searchAll();
    try testing.expectEqual(1, search.active_results.items.len);
    try testing.expectEqual(3, search.history_results.len);

    // New results are older than everything cached, so they append in
    // newest-to-oldest order: the boundary match first, then the row above.
    {
        const boundary = search.history_results.atPtr(1).view().untracked();
        try testing.expectEqual(newest, boundary.start.node);
        try testing.expectEqual(old_first, boundary.end.node);
        try testing.expectEqual(@as(size.CellCountInt, 1), boundary.start.y);
        try testing.expectEqual(@as(size.CellCountInt, 8), boundary.start.x);
        try testing.expectEqual(@as(size.CellCountInt, 0), boundary.end.y);
        try testing.expectEqual(@as(size.CellCountInt, 1), boundary.end.x);
        const str = try t.screens.active.selectionString(alloc, .{
            .sel = .init(boundary.start, boundary.end, false),
        });
        defer alloc.free(str);
        try testing.expectEqualStrings("Test", str);
    }
    {
        const oldest = search.history_results.atPtr(2).view().untracked();
        try testing.expectEqual(newest, oldest.start.node);
        try testing.expectEqual(@as(size.CellCountInt, 0), oldest.start.y);
        try testing.expectEqual(@as(size.CellCountInt, 0), oldest.start.x);
    }

    // The selection kept both its index and its target.
    try testing.expectEqual(selected_idx, search.selected.?.idx);
    {
        const selected_after = search.selectedMatch().?.untracked();
        try testing.expect(selected_before.start.eql(selected_after.start));
        try testing.expect(selected_before.end.eql(selected_after.end));
    }

    // Restore an even older page. Each incremental step is discovered from
    // the frontier left behind by the previous one.
    {
        var allocation = try list.allocatePage(.{ .cols = 10, .rows = 2 });
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = 2;
        for ("Test", 0..) |c, x| page.getRowAndCell(x, 0).cell.* = .init(c);
        try allocation.finalize(.prepend, .{});
    }
    const oldest_node = list.pages.first.?;
    try search.feed();
    try search.searchAll();
    try testing.expectEqual(4, search.history_results.len);
    try testing.expectEqual(
        oldest_node,
        search.history_results.atPtr(3).view().untracked().start.node,
    );
    try testing.expectEqual(selected_idx, search.selected.?.idx);
    {
        const selected_after = search.selectedMatch().?.untracked();
        try testing.expect(selected_before.start.eql(selected_after.start));
        try testing.expect(selected_before.end.eql(selected_after.end));
    }

    // With nothing new, a feed on the complete search stays complete.
    try search.feed();
    try testing.expect(search.state.isComplete());
    try testing.expectEqual(5, search.matchesLen());
}
