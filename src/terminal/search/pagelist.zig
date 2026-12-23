const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const terminal = @import("../main.zig");
const point = terminal.point;
const size = terminal.size;
const FlattenedHighlight = @import("../highlight.zig").Flattened;
const Page = terminal.Page;
const PageList = terminal.PageList;
const Pin = PageList.Pin;
const Selection = terminal.Selection;
const Screen = terminal.Screen;
const Terminal = @import("../Terminal.zig");
const SlidingWindow = @import("sliding_window.zig").SlidingWindow;
const SearchFilter = @import("../compress/Page.zig").SearchFilter;

/// Searches for a term in a PageList structure.
///
/// This searches in reverse order starting from the given node.
///
/// This assumes that nodes do not change contents. For nodes that change
/// contents, look at ActiveSearch, which is designed to re-search the active
/// area since it assumed to change. When integrating ActiveSearch with
/// PageListSearch, the caller should start the PageListSearch from the
/// returned node from ActiveSearch.update().
///
/// Concurrent access to a PageList or nodes in a PageList are not allowed,
/// so the caller should ensure that necessary locks are held. Each function
/// documents whether it accesses the PageList or not. For example, you can
/// safely call `next()` without holding a lock, but you must hold a lock
/// while calling `feed()`.
pub const PageListSearch = struct {
    /// The list we're searching.
    list: *PageList,

    /// The sliding window of page contents and nodes to search.
    window: SlidingWindow,

    /// The tracked pin for our current position in the pagelist. This
    /// will always point to the CURRENT node we're searching from so that
    /// we can track if we move.
    pin: *Pin,

    /// Hashes of the needle's longest usable ASCII n-grams in window order.
    hashes: []const u16,

    /// The frontier page was omitted, so it must be loaded if a later
    /// prepend introduces a new soft wrap from an older page into it.
    frontier_skipped: bool = false,

    const max_skipped_nodes = 1024;

    /// Initialize the page list search. The needle is copied so it can
    /// be freed immediately.
    ///
    /// Accesses the PageList/Node so the caller must ensure it is safe
    /// to do so if there is any concurrent access.
    pub fn init(
        alloc: Allocator,
        needle: []const u8,
        list: *PageList,
        start: *PageList.List.Node,
    ) Allocator.Error!PageListSearch {
        // We put a tracked pin into the node that we're starting from.
        // By using a tracked pin, we can keep our pagelist references safe
        // because if the pagelist prunes pages, the tracked pin will
        // be moved somewhere safe.
        const pin = try list.trackPin(.{
            .node = start,
            .y = start.rows() - 1,
            .x = start.cols() - 1,
        });
        errdefer list.untrackPin(pin);

        // Create our sliding window we'll use for searching.
        var window: SlidingWindow = try .init(alloc, .reverse, needle);
        errdefer window.deinit();

        const hashes = try SearchFilter.hashNeedle(alloc, window.needle);
        errdefer alloc.free(hashes);

        // We always feed our initial page data into the window, because
        // we have the lock anyways and this lets our `pin` point to our
        // current node and feed to work properly.
        _ = try window.appendAtRevision(start, list.node_revision);

        return .{
            .list = list,
            .window = window,
            .pin = pin,
            .hashes = hashes,
        };
    }

    /// Resume with only the newer context needed by previously unsearched
    /// starts. In reverse order this context alone cannot produce a match.
    pub fn resumeAfter(
        self: *PageListSearch,
        start: *PageList.List.Node,
        covered: *PageList.List.Node,
    ) Allocator.Error!void {
        try self.window.loadReverseOverlap(covered, start.next, self.list.node_revision);
        self.frontier_skipped = false;
        self.pin.node = covered;
        self.pin.y = covered.rows() - 1;
        self.pin.x = covered.cols() - 1;
        self.pin.garbage = false;
    }

    /// Modifies the PageList (to untrack a pin) so the caller must ensure
    /// that it is safe to do so.
    pub fn deinit(self: *PageListSearch) void {
        self.deinitListInvalid();
        self.list.untrackPin(self.pin);
    }

    /// Release owned search buffers after the PageList itself has already
    /// been destroyed. Its pin belonged to the PageList pool and was freed
    /// with that list, so it must not be untracked here.
    pub fn deinitListInvalid(self: *PageListSearch) void {
        self.window.alloc.free(self.hashes);
        self.window.deinit();
    }

    /// Return the next match in the loaded page nodes. If this returns
    /// null then the PageList search needs to be fed the next node(s).
    /// Call, `feed` to do this.
    ///
    /// Beware that the selection returned may point to a node that
    /// is freed if the caller does not hold necessary locks on the
    /// PageList while searching. The pins should be validated prior to
    /// final use.
    ///
    /// This does NOT access the PageList, so it can be called without
    /// a lock held.
    pub fn next(self: *PageListSearch) ?FlattenedHighlight {
        return self.window.next();
    }

    /// Feed more data to the sliding window from the pagelist. This feeds
    /// at least a needle's worth of data if available, unless the skip
    /// budget is reached first. It doesn't perform the search.
    ///
    /// This accesses nodes in the PageList, so the caller must ensure
    /// it is safe to do so (i.e. hold necessary locks).
    ///
    /// A true result means the search advanced, even if it only proved pages
    /// could not match and added no text. False means there is nothing left
    /// to feed.
    pub fn feed(self: *PageListSearch) Allocator.Error!bool {
        // If our pin becomes garbage it means wherever we were next
        // was reused and we can't make sense of our progress anymore.
        // It is effectively equivalent to reaching the end of the PageList.
        if (self.pin.garbage) return false;

        // Add at least enough data to find a single match.
        var rem = self.window.needle.len;

        // Prepending history can turn a previously open boundary into a
        // soft wrap. Restore the omitted context before appending that page.
        const first = self.pin.node.prev orelse return false;
        if (self.frontier_skipped and first.lastRowWrapped()) {
            _ = try self.window.appendAtRevision(self.pin.node, self.list.node_revision);
            self.frontier_skipped = false;
        }

        var skipped: usize = 0;
        var node_: ?*PageList.List.Node = first;
        while (node_) |node| : (node_ = node.prev) {
            const skip = self.canSkip(node);
            if (skip) {
                skipped += 1;
            } else {
                const appended = try self.window.appendAtRevision(node, self.list.node_revision);
                rem -|= appended.content_len;

                // Under the feed lock, cache exactly the bytes just appended
                // in reverse search order, without reading the page again.
                if (node.summary() != null and node.searchFilter().len == 0) {
                    node.cacheSearchFilter(self.window.appendedText(appended.content_len));
                }
            }

            // Skipped pages are covered just like pages searched in the window.
            self.pin.node = node;
            self.pin.y = node.rows() - 1;
            self.pin.x = node.cols() - 1;
            self.pin.garbage = false;
            self.frontier_skipped = skip;

            if (rem == 0 or skipped == max_skipped_nodes) break;
        }

        // Report skip-only progress so the caller can record the new
        // coverage frontier before another feed or search completion.
        return rem < self.window.needle.len or skipped > 0;
    }

    fn canSkip(self: *const PageListSearch, node: *PageList.List.Node) bool {
        if (self.hashes.len == 0) return false;
        const summary = node.summary() orelse return false;
        if (summary.last_row_wrapped) return false;
        if (!SearchFilter.excludes(node.searchFilter(), self.hashes)) return false;

        // Both seams must be hard: with no newline in the needle, every
        // match touching this page would have to lie wholly inside it.
        // Dropping a run of such pages still leaves the nearest older
        // retained page's hard newline (appendPage emits one even for a
        // blank page). next() prunes only a prefix of the reverse stream,
        // so it cannot remove that separator between retained text.
        // resumeAfter seeds real newer context via loadReverseOverlap,
        // at most needle.len - 1 bytes, so it cannot search a skipped
        // page by itself and still respects the hard break.
        return if (node.prev) |prev| !prev.lastRowWrapped() else true;
    }
};

test "simple search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: PageListSearch = try .init(
        alloc,
        "Fizz",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);

    // We should not be able to feed since we have one page
    try testing.expect(!try search.feed());
}

test "feed multiple pages with matches" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    // Fill up first page
    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;
    for (0..first_page_rows - 1) |_| s.nextSlice("\r\n");
    s.nextSlice("Fizz");
    try testing.expect(t.screens.active.pages.pages.first == t.screens.active.pages.pages.last);

    // Create second page
    s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);
    s.nextSlice("Buzz\r\nFizz");

    var search: PageListSearch = try .init(
        alloc,
        "Fizz",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    // First match on the last page
    const sel1 = search.next();
    try testing.expect(sel1 != null);
    try testing.expect(search.next() == null);

    // Feed should succeed and load the first page
    try testing.expect(try search.feed());

    // Now we should find the match on the first page
    const sel2 = search.next();
    try testing.expect(sel2 != null);
    try testing.expect(search.next() == null);

    // No more pages to feed
    try testing.expect(!try search.feed());
}

test "feed multiple pages no matches" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    // Fill up first page
    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;
    for (0..first_page_rows - 1) |_| s.nextSlice("\r\n");
    s.nextSlice("Hello");

    // Create second page
    s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);
    s.nextSlice("World");

    var search: PageListSearch = try .init(
        alloc,
        "Nope",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    // No matches on last page
    try testing.expect(search.next() == null);

    // Feed first page
    try testing.expect(try search.feed());

    // Still no matches
    try testing.expect(search.next() == null);

    // No more pages
    try testing.expect(!try search.feed());
}

test "feed iteratively through multiple matches" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 80, .rows = 24 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;

    // Fill first page with a match at the end
    for (0..first_page_rows - 1) |_| s.nextSlice("\r\n");
    s.nextSlice("Page1Test");
    try testing.expect(t.screens.active.pages.pages.first == t.screens.active.pages.pages.last);

    // Create second page with a match
    s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);
    s.nextSlice("Page2Test");

    var search: PageListSearch = try .init(
        alloc,
        "Test",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    // Match on page 2
    try testing.expect(search.next() != null);
    try testing.expect(search.next() == null);

    // Feed page 1
    try testing.expect(try search.feed());
    try testing.expect(search.next() != null);
    try testing.expect(search.next() == null);

    // No more pages
    try testing.expect(!try search.feed());
}

test "feed with match spanning page boundary" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 80, .rows = 24 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;

    // Fill first page ending with "Te"
    for (0..first_page_rows - 1) |_| s.nextSlice("\r\n");
    for (0..t.screens.active.pages.cols - 2) |_| s.nextSlice("x");
    s.nextSlice("Te");
    try testing.expect(t.screens.active.pages.pages.first == t.screens.active.pages.pages.last);

    // Second page starts with "st"
    s.nextSlice("st");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);

    var search: PageListSearch = try .init(
        alloc,
        "Test",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    // No complete match on last page alone (only has "st")
    try testing.expect(search.next() == null);

    // Feed first page - this should give us enough data to find "Test"
    try testing.expect(try search.feed());

    // Should find the spanning match
    const h = search.next().?;
    const sel = h.untracked();
    try testing.expect(sel.start.node != sel.end.node);
    {
        const str = try t.screens.active.selectionString(
            alloc,
            .{ .sel = .init(sel.start, sel.end, false) },
        );
        defer alloc.free(str);
        try testing.expectEqualStrings(str, "Test");
    }

    // No more matches
    try testing.expect(search.next() == null);

    // No more pages
    try testing.expect(!try search.feed());
}

test "compressed history match spanning page boundary remains compressed" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 80,
        .rows = 24,
        .max_scrollback_bytes = 10 * 1024 * 1024,
    });
    defer t.deinit(alloc);

    var stream = t.vtStream();
    defer stream.deinit();

    const pages = &t.screens.active.pages;
    const first = pages.pages.first.?;
    const first_page_rows = first.capacity().rows;

    // Put half the needle on either side of a soft-wrapped page boundary.
    for (0..first_page_rows - 1) |_| stream.nextSlice("\r\n");
    for (0..pages.cols - 2) |_| stream.nextSlice("x");
    stream.nextSlice("Test");
    const second = first.next.?;
    try testing.expectEqual(second, pages.pages.last.?);

    // Move both matching pages completely into history. The third page holds
    // the active area, making the first two eligible for compression.
    while (pages.pages.last.? == second) stream.nextSlice("\r\n");
    for (0..pages.rows) |_| stream.nextSlice("\r\n");
    try testing.expect(pages.getTopLeft(.active).node != second);

    _ = pages.compress(.full);
    try testing.expectEqual(PageList.List.Node.Storage.compressed, first.storage());
    try testing.expectEqual(PageList.List.Node.Storage.compressed, second.storage());
    const compressed = pages.memoryStats();
    try testing.expect(compressed.compressed_pages >= 2);

    var search: PageListSearch = try .init(
        alloc,
        "Test",
        pages,
        pages.pages.last.?,
    );
    defer search.deinit();

    // Drain and feed incrementally until the boundary match is available. The
    // exact number of feeds depends on how much blank-page text the formatter
    // trims, so bound progress by the number of pages rather than encoding
    // that implementation detail in the test.
    var found: ?FlattenedHighlight = null;
    for (0..pages.totalPages() + 1) |_| {
        if (search.next()) |match| {
            found = match;
            break;
        }
        if (!try search.feed()) break;
    }
    try testing.expect(found != null);

    const match = found.?.untracked();
    try testing.expectEqual(first, match.start.node);
    try testing.expectEqual(second, match.end.node);
    try testing.expectEqual(@as(size.CellCountInt, pages.cols - 2), match.start.x);
    try testing.expectEqual(@as(size.CellCountInt, 1), match.end.x);

    // Search owns formatted text and coordinate maps, not page snapshots.
    // The raw mappings remain discarded; only the filters add memory.
    var warmed = pages.memoryStats();
    try testing.expect(warmed.search_filter_bytes > 0);
    warmed.search_filter_bytes = 0;
    try testing.expectEqual(compressed, warmed);
    try testing.expectEqual(PageList.List.Node.Storage.compressed, first.storage());
    try testing.expectEqual(PageList.List.Node.Storage.compressed, second.storage());
}

test "feed with match spanning page boundary with newline" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 80, .rows = 24 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    const first_page_rows = t.screens.active.pages.pages.first.?.capacity().rows;

    // Fill first page ending with "Te"
    for (0..first_page_rows - 1) |_| s.nextSlice("\r\n");
    for (0..t.screens.active.pages.cols - 2) |_| s.nextSlice("x");
    s.nextSlice("Te");
    try testing.expect(t.screens.active.pages.pages.first == t.screens.active.pages.pages.last);

    // Second page starts with "st"
    s.nextSlice("\r\n");
    try testing.expect(t.screens.active.pages.pages.first != t.screens.active.pages.pages.last);
    s.nextSlice("st");

    var search: PageListSearch = try .init(
        alloc,
        "Test",
        &t.screens.active.pages,
        t.screens.active.pages.pages.last.?,
    );
    defer search.deinit();

    // Should not find any matches since we broke with an explicit newline.
    try testing.expect(search.next() == null);
    try testing.expect(try search.feed());
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());
}

test "feed with pruned page" {
    const alloc = testing.allocator;

    // Zero here forces minimum max size to effectively two pages.
    var p: PageList = try .init(alloc, .{
        .cols = 80,
        .rows = 24,
        .max_size = 0,
    });
    defer p.deinit();

    // Grow to capacity
    const page1_node = p.pages.last.?;
    const page1 = page1_node.page();
    for (0..page1.capacity.rows - page1.size.rows) |_| {
        try testing.expect(try p.grow() == null);
    }

    // Grow and allocate one more page. Then fill that page up.
    const page2_node = (try p.grow()).?;
    const page2 = page2_node.page();
    for (0..page2.capacity.rows - page2.size.rows) |_| {
        try testing.expect(try p.grow() == null);
    }

    // Setup search and feed until we can't
    var search: PageListSearch = try .init(
        alloc,
        "Test",
        &p,
        p.pages.last.?,
    );
    defer search.deinit();
    try testing.expect(try search.feed());
    try testing.expect(!try search.feed());

    // Next should create a new page, but it should reuse our first
    // page since we're at max size.
    const new = (try p.grow()).?;
    try testing.expect(p.pages.last.? == new);

    // Our first should now be page2 and our last should be page1
    try testing.expectEqual(page2_node, p.pages.first.?);
    try testing.expectEqual(page1_node, p.pages.last.?);

    // Feed should still do nothing
    try testing.expect(!try search.feed());
}

test "feed keeps its tracked pin within a shorter page" {
    const alloc = testing.allocator;
    var pages: PageList = try .init(alloc, .{
        .cols = 10,
        .rows = 2,
    });
    defer pages.deinit();

    const first = pages.pages.first.?;
    while (first.rows() < first.capacity().rows) _ = try pages.grow();

    const second = (try pages.grow()).?;
    while (second.rows() < second.capacity().rows) _ = try pages.grow();

    try pages.split(.{ .node = first, .y = 1, .x = 0 });
    const shorter = first.next.?;
    try testing.expect(shorter.rows() < second.rows());

    var search: PageListSearch = try .init(
        alloc,
        "x",
        &pages,
        second,
    );
    defer search.deinit();

    try testing.expect(try search.feed());
    try testing.expectEqual(shorter, search.pin.node);
    try testing.expect(pages.pinIsValid(search.pin.*));
}

test "feed discovers pages prepended after exhaustion" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{
        .cols = 10,
        .rows = 10,
        .max_scrollback_bytes = std.math.maxInt(usize),
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz");

    // Exhaust the list: one match on the only page and nothing left to feed.
    const pages = &t.screens.active.pages;
    var search: PageListSearch = try .init(
        alloc,
        "Fizz",
        pages,
        pages.pages.last.?,
    );
    defer search.deinit();
    try testing.expect(search.next() != null);
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());

    // Prepend an older page the way incremental snapshot history restore
    // does. The frontier pin names the page that used to be first, and
    // finalize keeps that node's identity, so the pin now has a `prev`.
    const old_first = pages.pages.first.?;
    {
        var allocation = try pages.allocatePage(.{ .cols = 10, .rows = 2 });
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = 2;
        for ("Fizz", 0..) |c, x| page.getRowAndCell(x, 1).cell.* = .init(c);
        try allocation.finalize(.prepend, .{});
    }
    const prepended = pages.pages.first.?;
    try testing.expect(prepended != old_first);
    try testing.expectEqual(old_first, search.pin.node);

    // Feeding resumes into the restored history and finds its match.
    try testing.expect(try search.feed());
    try testing.expectEqual(prepended, search.pin.node);
    const h = search.next().?;
    const sel = h.untracked();
    try testing.expectEqual(prepended, sel.start.node);
    try testing.expectEqual(prepended, sel.end.node);
    try testing.expectEqual(@as(size.CellCountInt, 1), sel.start.y);
    try testing.expectEqual(@as(size.CellCountInt, 0), sel.start.x);
    try testing.expectEqual(@as(size.CellCountInt, 3), sel.end.x);
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());
}

fn feedReference(self: *PageListSearch) Allocator.Error!bool {
    if (self.pin.garbage) return false;

    var rem = self.window.needle.len;
    var node_ = self.pin.node.prev;
    while (node_) |node| : (node_ = node.prev) {
        rem -|= (try self.window.appendAtRevision(node, self.list.node_revision)).content_len;
        self.pin.node = node;
        self.pin.y = node.rows() - 1;
        self.pin.x = node.cols() - 1;
        self.pin.garbage = false;
        if (rem == 0) break;
    }

    return rem < self.window.needle.len;
}

const TestScreenSearch = @import("screen.zig").ScreenSearch;

fn searchReference(search: *TestScreenSearch) !void {
    while (true) search.tick() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FeedRequired => {
            search.state = if (try feedReference(&search.history.?.searcher)) .history else .complete;
        },
        error.SearchComplete => return,
    };
}

fn setTestRow(page: *Page, y: size.CellCountInt, text: []const u8) void {
    const row = page.getRow(y);
    const cells = page.getCells(row);
    for (cells[0..text.len], text) |*cell, byte| cell.* = .init(byte);
    if (text.len != 0) row.markWritten();
}

fn prependTestRow(list: *PageList, text: []const u8, wrap: bool, compress: bool) !void {
    var allocation = try list.allocatePage(.{ .cols = list.cols, .rows = 1 });
    defer allocation.deinit();
    const page = allocation.page();
    page.size.rows = 1;
    setTestRow(page, 0, text);
    page.getRow(0).wrap = wrap;
    try allocation.finalize(.prepend, .{ .compress = compress });
}

fn populateTestHistory(list: *PageList, seed: u64, compression: enum { none, partial, full }) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();

    setTestRow(list.pages.last.?.page(), 0, "baBAba");
    const count = random.intRangeAtMost(usize, 6, 11);
    for (0..count) |index| {
        const rows = random.intRangeAtMost(size.CellCountInt, 2, 8);
        var allocation = try list.allocatePage(.{
            .rows = rows,
            .cols = list.cols,
            .grapheme_bytes = 128,
        });
        defer allocation.deinit();
        const page = allocation.page();
        page.size.rows = rows;

        for (0..rows) |y| {
            const row = page.getRow(y);
            if (y > 0) row.wrap_continuation = page.getRow(y - 1).wrap;
            row.wrap = y < rows - 1 and random.boolean();
            const lines = [_][]const u8{ "", " ", "xyz", "aBaBaBA", "a \t b", "Test", "Ff Ee", "prefix" };
            const text = if (index == 2 and y == 0)
                "st"
            else if (index == 3 and y == rows - 1)
                "Te"
            else
                lines[random.uintLessThan(usize, lines.len)];
            setTestRow(page, @intCast(y), text);

            if (text.len != 0) row.semantic_prompt = if (random.boolean()) .prompt else .none;
        }

        if (index == 2) page.getRow(0).wrap_continuation = true;
        if (index == 3) page.getRow(rows - 1).wrap = true;
        if (index % 3 == 0) {
            const row = page.getRow(0);
            const cells = page.getCells(row);
            cells[10] = .init(0x96EA);
            cells[10].wide = .wide;
            cells[11] = .{ .wide = .spacer_tail };
            cells[12] = .init('e');
            try page.appendGrapheme(row, &cells[12], 0x0301);
            row.markWritten();
        }

        const compress = switch (compression) {
            .none => false,
            .partial => index % 2 == 0,
            .full => true,
        };
        try allocation.finalize(.prepend, .{ .compress = compress });
        try testing.expectEqual(compress, list.pages.first.?.summary() != null);
    }
}

fn warmTestHistory(list: *PageList) !void {
    var warmer: PageListSearch = try .init(testing.allocator, "!", list, list.pages.last.?);
    defer warmer.deinit();
    while (true) {
        while (warmer.next() != null) {}
        if (!try warmer.feed()) break;
    }
}

fn testNodeIndex(list: *const PageList, target: *PageList.List.Node) usize {
    var node = list.pages.first.?;
    var index: usize = 0;
    while (node != target) : (index += 1) node = node.next.?;
    return index;
}

fn expectSameTestMatches(expected: *const TestScreenSearch, actual: *const TestScreenSearch) !void {
    try testing.expectEqual(expected.matchesLen(), actual.matchesLen());
    for (0..expected.matchesLen()) |i| {
        const a = expected.matchAt(i).?;
        const b = actual.matchAt(i).?;
        try testing.expectEqual(a.top_x, b.top_x);
        try testing.expectEqual(a.bot_x, b.bot_x);
        try testing.expectEqual(a.chunks.len, b.chunks.len);
        for (0..a.chunks.len) |j| {
            const ca = a.chunks.get(j);
            const cb = b.chunks.get(j);
            try testing.expectEqual(ca.start, cb.start);
            try testing.expectEqual(ca.end, cb.end);
            try testing.expectEqual(
                testNodeIndex(&expected.screen.pages, ca.node),
                testNodeIndex(&actual.screen.pages, cb.node),
            );
        }
    }
}

fn searchIncrementally(search: *TestScreenSearch) !void {
    for (0..search.screen.pages.totalPages() * 2 + 4) |_| {
        search.tick() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FeedRequired => try search.feed(),
            error.SearchComplete => return,
        };
    }
    return error.TestUnexpectedResult;
}

test "compressed ScreenSearch matches the unfiltered search in order" {
    const alloc = testing.allocator;
    const opts: Terminal.Options = .{
        .cols = 24,
        .rows = 5,
        .max_scrollback_bytes = std.math.maxInt(usize),
    };
    var prng: std.Random.DefaultPrng = .init(0x0BAD_C01D);
    const random = prng.random();
    const needles = [_][]const u8{
        "tEsT",      "ABA",  "aaaba", "BAbaB", " ", "a \t b", "\t", "XYZ",
        "zzzz",      "st\n", "\n",    "BA\n",
        "雪",
        "雪e",
        "e\u{0301}",
        "雪z",
    };

    for (0..128) |case| {
        var plain: Terminal = try .init(testing.io, alloc, opts);
        defer plain.deinit(alloc);
        var cold: Terminal = try .init(testing.io, alloc, opts);
        defer cold.deinit(alloc);
        const seed = random.int(u64);
        try populateTestHistory(&plain.screens.active.pages, seed, .none);
        try populateTestHistory(&cold.screens.active.pages, seed, if (case % 2 == 0) .full else .partial);
        try testing.expectEqual(@as(usize, 0), cold.screens.active.pages.memoryStats().search_filter_bytes);

        for (0..24) |i| {
            var buf: [16]u8 = undefined;
            const needle = if (i < needles.len) needles[i] else generated: {
                const sample = "aBAbaBA tESt\t\n";
                const start = random.uintLessThan(usize, sample.len);
                const len = random.intRangeAtMost(usize, 1, sample.len - start);
                for (buf[0..len], sample[start..][0..len]) |*dst, byte| {
                    dst.* = if (random.boolean()) std.ascii.toUpper(byte) else std.ascii.toLower(byte);
                }
                break :generated buf[0..len];
            };
            var expected: TestScreenSearch = try .init(alloc, plain.screens.active, needle);
            defer expected.deinit();
            try searchReference(&expected);
            if (i == 0) {
                var cross_page = false;
                for (0..expected.matchesLen()) |j| {
                    if (expected.matchAt(j).?.chunks.len > 1) cross_page = true;
                }
                try testing.expect(cross_page);
            }
            var actual: TestScreenSearch = try .init(alloc, cold.screens.active, needle);
            defer actual.deinit();

            if ((case / 2 + i) % 2 == 0) try actual.searchAll() else try searchIncrementally(&actual);
            try expectSameTestMatches(&expected, &actual);
            if (i == 0) try testing.expect(cold.screens.active.pages.memoryStats().search_filter_bytes > 0);
        }
    }
}

test "feed caches every ASCII bigram and trigram from the formatted page" {
    const alloc = testing.allocator;
    const PageFormatter = @import("../formatter.zig").PageFormatter;
    var pages: PageList = try .init(alloc, .{ .cols = 130, .rows = 2 });
    defer pages.deinit();
    var search: PageListSearch = try .init(alloc, "%%%%%", &pages, pages.pages.last.?);
    defer search.deinit();
    var prng: std.Random.DefaultPrng = .init(0x7E87_C01D);
    const random = prng.random();

    for (0..131) |len| {
        var allocation = try pages.allocatePage(.{
            .cols = pages.cols,
            .rows = 1,
            .styles = 8,
            .grapheme_bytes = 128,
        });
        defer allocation.deinit();
        const fixture = allocation.page();
        fixture.size.rows = 1;
        const row = fixture.getRow(0);
        const hard = len % 2 == 1;
        row.wrap = !hard;

        // Keep the requested UTF-8 length even with wide characters,
        // combining marks, spaces from empty cells, and a hard break.
        const content_len = len - @intFromBool(hard);
        const kind: enum { ascii, narrow, wide, grapheme } = if (content_len < 3) .ascii else switch (len % 4) {
            0 => .ascii,
            1 => .narrow,
            2 => .wide,
            else => .grapheme,
        };
        const extra: usize = switch (kind) {
            .ascii => 0,
            .narrow, .wide => 1,
            .grapheme => 2,
        };
        const cells = fixture.getCells(row)[0 .. content_len - extra];
        for (cells) |*cell| cell.* = .init(random.intRangeAtMost(u8, 'A', 'z'));
        if (cells.len > 0) row.markWritten();
        if (cells.len > 2) {
            if (len % 3 == 0) cells[0] = .{};
            if (len % 5 == 0) cells[1] = .init('\t');
        }
        if (kind != .ascii) {
            const x = random.uintLessThan(usize, cells.len - @intFromBool(kind == .wide));
            switch (kind) {
                .ascii => unreachable,
                .narrow => cells[x] = .init(0x00E9),
                .wide => {
                    cells[x] = .init(0x754C);
                    cells[x].wide = .wide;
                    cells[x + 1] = .{ .wide = .spacer_tail };
                },
                .grapheme => {
                    cells[x] = .init('e');
                    try fixture.appendGrapheme(row, &cells[x], 0x0301);
                },
            }
        }
        if (cells.len > 0 and len % 7 == 0) {
            cells[0].style_id = try fixture.styles.add(fixture.memory, .{ .flags = .{ .bold = true } });
            row.styled = true;
        }

        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        try PageFormatter.init(fixture, .{ .emit = .plain, .unwrap = true }).format(&output.writer);
        if (hard) try output.writer.writeByte('\n');
        const text = output.written();
        try testing.expectEqual(len, text.len);
        std.mem.reverse(u8, text);

        try allocation.finalize(.prepend, .{ .compress = true });
        const node = pages.pages.first.?;
        try testing.expect(node.summary() != null);
        try testing.expectEqual(@as(usize, 0), node.searchFilter().len);
        try testing.expectEqual(len != 0, try search.feed());
        try testing.expectEqual(node, search.pin.node);
        try testing.expect(search.next() == null);

        const bitmap = node.searchFilter();
        try testing.expect(bitmap.len > 0);
        inline for (2..4) |width| {
            if (text.len >= width) {
                for (0..text.len - width + 1) |start| gram: {
                    const bytes = text[start..][0..width];
                    for (bytes) |byte| {
                        if (byte >= 0x80) break :gram;
                    }
                    try testing.expect(!SearchFilter.excludes(bitmap, &.{SearchFilter.hashGram(bytes)}));
                }
            }
        }
    }
}

test "allocation failure warming filters leaves ScreenSearch results unchanged" {
    const alloc = testing.allocator;
    const opts: Terminal.Options = .{
        .cols = 24,
        .rows = 5,
        .max_scrollback_bytes = std.math.maxInt(usize),
    };
    var plain: Terminal = try .init(testing.io, alloc, opts);
    defer plain.deinit(alloc);
    try populateTestHistory(&plain.screens.active.pages, 0xFA11, .none);

    var failing: testing.FailingAllocator = .init(alloc, .{});
    const page_alloc = failing.allocator();
    var cold: Terminal = try .init(testing.io, page_alloc, opts);
    defer cold.deinit(page_alloc);
    const list = &cold.screens.active.pages;
    try populateTestHistory(list, 0xFA11, .full);
    const compressed = list.memoryStats();
    try testing.expectEqual(@as(usize, 0), compressed.search_filter_bytes);

    var expected: TestScreenSearch = try .init(alloc, plain.screens.active, "Test");
    defer expected.deinit();
    try searchReference(&expected);
    var actual: TestScreenSearch = try .init(alloc, cold.screens.active, "Test");
    defer actual.deinit();
    failing.fail_index = failing.alloc_index;

    try actual.searchAll();
    try expectSameTestMatches(&expected, &actual);
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(compressed, list.memoryStats());
}

test "absent needle skips compressed pages in bounded allocation-free feeds" {
    const alloc = testing.allocator;
    var pages: PageList = try .init(alloc, .{
        .cols = 8,
        .rows = 2,
        .max_size = std.math.maxInt(usize),
    });
    defer pages.deinit();
    for (0..PageListSearch.max_skipped_nodes + 1) |_| {
        try prependTestRow(&pages, "", false, true);
    }

    const before = pages.memoryStats();
    try testing.expectEqual(@as(usize, PageListSearch.max_skipped_nodes + 1), before.compressed_pages);
    try testing.expectEqual(@as(usize, 0), before.search_filter_bytes);
    try warmTestHistory(&pages);
    const warmed = pages.memoryStats();
    try testing.expect(warmed.search_filter_bytes > 0);
    try testing.expectEqual(before.compressed_pages, warmed.compressed_pages);
    try testing.expectEqual(before.resident_backing_bytes, warmed.resident_backing_bytes);

    var failing: testing.FailingAllocator = .init(alloc, .{});
    var search: PageListSearch = try .init(failing.allocator(), "absent", &pages, pages.pages.last.?);
    defer search.deinit();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;

    const first = pages.pages.first.?;
    try testing.expect((try search.window.appendIfWrapped(first)) == null);
    try testing.expect((try search.window.appendEditSuffix(first, 0, 5, false)) == null);
    try testing.expect(search.next() == null);
    try testing.expect(try search.feed());
    try testing.expectEqual(first.next.?, search.pin.node);
    try testing.expect(search.next() == null);
    try testing.expect(try search.feed());
    try testing.expectEqual(first, search.pin.node);
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(warmed, pages.memoryStats());
}

test "dropping an isolated compressed page keeps the neighboring hard break" {
    const alloc = testing.allocator;
    var pages: PageList = try .init(alloc, .{ .cols = 8, .rows = 2 });
    defer pages.deinit();
    setTestRow(pages.pages.last.?.page(), 0, "st");
    try prependTestRow(&pages, "", false, true);
    const skipped = pages.pages.first.?;
    try prependTestRow(&pages, "Te", false, false);
    try warmTestHistory(&pages);

    var search: PageListSearch = try .init(alloc, "Test", &pages, pages.pages.last.?);
    defer search.deinit();
    try testing.expect(search.canSkip(skipped));
    try testing.expect(search.next() == null);
    try testing.expect(try search.feed());
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());
}

test "extending a search after a skip-only feed reuses covered history" {
    const alloc = testing.allocator;
    var terminal_: Terminal = try .init(testing.io, alloc, .{ .cols = 8, .rows = 2 });
    defer terminal_.deinit(alloc);
    const screen = terminal_.screens.active;
    try prependTestRow(&screen.pages, "", false, true);
    try warmTestHistory(&screen.pages);

    var prefix: TestScreenSearch = try .init(alloc, screen, "absent");
    defer prefix.deinit();
    try prefix.searchAll();

    var extended = (try prefix.extend("absentee")) orelse return error.TestUnexpectedResult;
    defer extended.deinit();
    try searchIncrementally(&extended);
    try testing.expectEqual(@as(usize, 0), extended.matchesLen());
}

test "soft-wrapped prepend reloads a skipped frontier page" {
    const alloc = testing.allocator;
    var pages: PageList = try .init(alloc, .{ .cols = 8, .rows = 2 });
    defer pages.deinit();
    try prependTestRow(&pages, "st", false, true);
    const frontier = pages.pages.first.?;
    try warmTestHistory(&pages);

    var search: PageListSearch = try .init(alloc, "Test", &pages, pages.pages.last.?);
    defer search.deinit();
    try testing.expect(search.canSkip(frontier));
    var reference: PageListSearch = try .init(alloc, "Test", &pages, pages.pages.last.?);
    defer reference.deinit();
    try testing.expect(search.next() == null);
    try testing.expect(reference.next() == null);
    try testing.expect(try search.feed());
    try testing.expect(search.next() == null);
    try testing.expect(!try search.feed());
    try testing.expect(try feedReference(&reference));
    try testing.expect(reference.next() == null);
    try testing.expect(!try feedReference(&reference));
    try testing.expectEqual(frontier, search.pin.node);

    try prependTestRow(&pages, "Te", true, false);
    try testing.expect(try search.feed());
    try testing.expect(try feedReference(&reference));
    const observed = search.next().?;
    const expected = reference.next().?;
    try testing.expectEqual(expected.top_x, observed.top_x);
    try testing.expectEqual(expected.bot_x, observed.bot_x);
    try testing.expectEqual(expected.chunks.len, observed.chunks.len);
    for (0..expected.chunks.len) |i| {
        try testing.expectEqual(expected.chunks.get(i), observed.chunks.get(i));
    }
    try testing.expectEqual(frontier, observed.endPin().node);
    try testing.expect(frontier.summary() != null);
}
