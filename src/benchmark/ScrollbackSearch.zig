//! Benchmarks terminal search, including the primary screen's scrollback.
//! The single-screen modes search the primary screen; `live` and `edit`
//! use the same terminal-level search as the search thread.
//!
//! ## Input
//!
//! `--data` names a pre-generated VT byte stream. Parsing happens during setup
//! and is not part of the benchmark's timed region. Use the same saved corpus,
//! terminal dimensions, and scrollback limit when comparing revisions.
//!
//! `--compress` compresses cold scrollback during setup. Every search then
//! decodes those pages, as it does in a terminal whose idle history has been
//! compressed.
//!
//! ## Modes
//!
//! * `noop` parses the corpus but searches nothing. This is the process and
//!   setup baseline for the other modes.
//! * `typing` searches for every prefix of `--needle` in turn, starting a new
//!   search for each one, as the search thread does when the needle changes
//!   while a user types.
//! * `report` runs `typing` and prints the timings of each prefix's search,
//!   including the longest single history `feed`. It is intended for
//!   inspecting a corpus rather than timing comparisons.
//! * `completed-feed` completes a search during setup, then writes one line
//!   and calls `ScreenSearch.feed` on that search in each iteration.
//! * `navigate` completes a search during setup, then selects one result per
//!   iteration, moving forward through the matches and then backward.
//! * `live` keeps a `TerminalSearch` open. Each iteration writes `--live-lines`
//!   deterministic lines, feeds the search, and runs it until it catches up.
//! * `edit` runs a `TerminalSearch` for each UTF-8 code point added to or
//!   deleted from the needle, ending each iteration with no active search.
//!
//! `--loops` is the number of iterations of the selected workload.
//!
//! ## Examples
//!
//!     ghostty-bench +scrollback-search --mode=report --data=/tmp/log.vt
//!
//!     hyperfine --warmup 3 \
//!       'ghostty-bench +scrollback-search --mode=noop --data=/tmp/log.vt' \
//!       'ghostty-bench +scrollback-search --mode=typing --data=/tmp/log.vt'
const ScrollbackSearch = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminalpkg = @import("../terminal/main.zig");
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const Terminal = terminalpkg.Terminal;
const Screen = terminalpkg.Screen;
const ScreenSearch = terminalpkg.search.Screen;
const TerminalSearch = terminalpkg.search.Terminal;
const global = @import("../global.zig");

const log = std.log.scoped(.@"scrollback-search-bench");

alloc: Allocator,
opts: Options,
terminal: Terminal,
prepared: union(enum) {
    none,
    screen: ScreenSearch,
    terminal: TerminalSearch,
} = .none,

pub const Options = struct {
    /// Set by the shared CLI parser so string options remain valid for the
    /// lifetime of the benchmark implementation.
    _arena: ?std.heap.ArenaAllocator = null,

    /// Select the search performed inside the timed benchmark.
    mode: Mode = .typing,

    /// The term to search for (or to type in the prefix-based modes).
    needle: []const u8 = "error",

    /// Number of iterations in each benchmark step.
    loops: u32 = 1,

    /// Number of output lines in each live search iteration.
    @"live-lines": u32 = 10,

    /// Compress cold scrollback during setup.
    compress: bool = false,

    /// Dimensions used to construct the terminal which consumes the corpus.
    @"terminal-rows": u16 = 80,
    @"terminal-cols": u16 = 120,

    /// Maximum primary-screen scrollback allocation in bytes. The default
    /// matches the `scrollback-limit-bytes` config default.
    @"max-scrollback": usize = 50_000_000,

    /// Pre-generated VT corpus. `-` reads stdin, although a regular file is
    /// strongly recommended so comparisons can reuse identical input bytes.
    data: ?[]const u8 = null,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    /// Establish process and setup overhead without searching.
    noop,

    /// Search for every prefix of the needle, one fresh search each.
    typing,

    /// Like typing, but print per-prefix timings.
    report,

    /// Feed a complete screen search once per new line of output.
    @"completed-feed",

    /// Select matches in a complete screen search.
    navigate,

    /// Keep an active terminal search while output arrives.
    live,

    /// Type and erase a term using terminal searches.
    edit,
};

pub fn create(
    alloc: Allocator,
    opts: Options,
) !*ScrollbackSearch {
    const ptr = try alloc.create(ScrollbackSearch);
    errdefer alloc.destroy(ptr);

    ptr.* = .{
        .alloc = alloc,
        .opts = opts,
        .terminal = try .init(global.io(), alloc, .{
            .rows = opts.@"terminal-rows",
            .cols = opts.@"terminal-cols",
            .max_scrollback_bytes = opts.@"max-scrollback",
        }),
    };
    return ptr;
}

pub fn destroy(self: *ScrollbackSearch, alloc: Allocator) void {
    teardown(self);
    self.terminal.deinit(alloc);
    alloc.destroy(self);
}

pub fn benchmark(self: *ScrollbackSearch) Benchmark {
    return .init(self, .{
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .typing => stepTyping,
            .report => stepReport,
            .@"completed-feed" => stepCompletedFeed,
            .navigate => stepNavigate,
            .live => stepLive,
            .edit => stepEdit,
        },
        .setupFn = setup,
        .teardownFn = teardown,
    });
}

/// Reset the terminal and consume the complete VT corpus before timing starts.
fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    self.terminal.fullReset();

    self.loadCorpus() catch |err| {
        log.warn("failed to prepare scrollback search benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };

    if (self.opts.compress and
        self.screen().pages.compress(.full) == .unsupported)
    {
        log.warn("scrollback compression is unsupported on this target", .{});
        return error.BenchmarkFailed;
    }

    self.prepareSearch() catch |err| {
        log.warn("failed to prepare search state err={}", .{err});
        return error.BenchmarkFailed;
    };
}

fn teardown(ptr: *anyopaque) void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    switch (self.prepared) {
        .none => {},
        .screen => |*s| s.deinit(),
        .terminal => |*s| s.deinit(&self.terminal),
    }
    self.prepared = .none;
}

fn prepareSearch(self: *ScrollbackSearch) !void {
    const needle = self.opts.needle;
    switch (self.opts.mode) {
        .noop, .typing, .report => {},
        .edit => if (!std.unicode.utf8ValidateSlice(needle)) return error.InvalidUtf8,
        .@"completed-feed", .navigate => {
            if (needle.len == 0) return error.EmptyNeedle;
            if (self.opts.mode == .@"completed-feed") {
                _ = try self.terminal.switchScreen(.primary);
                try self.prepareOutput();
            }
            var s: ScreenSearch = try .init(self.alloc, self.screen(), needle);
            errdefer s.deinit();
            try s.searchAll();
            self.prepared = .{ .screen = s };
        },
        .live => {
            if (needle.len == 0) return error.EmptyNeedle;
            try self.prepareOutput();
            var s: TerminalSearch = try .init(self.alloc, needle);
            errdefer s.deinit(&self.terminal);
            try self.catchUp(&s, false);
            self.prepared = .{ .terminal = s };
        },
    }
}

fn prepareOutput(self: *ScrollbackSearch) !void {
    const t = &self.terminal;
    // New output starts on a blank line and scrolls the whole screen.
    t.status_display = .main;
    t.scrolling_region = .{
        .top = 0,
        .bottom = t.rows - 1,
        .left = 0,
        .right = t.cols - 1,
    };
    t.setCursorPos(t.rows, 1);
    try t.linefeed();
}

fn writeLine(self: *ScrollbackSearch) !void {
    const t = &self.terminal;
    const text = "error: benchmark output";
    try t.printSliceAscii(text[0..@min(t.cols, text.len)]);
    t.carriageReturn();
    try t.linefeed();
}

/// Feed a terminal change, then drive ticks until the thread would go idle.
fn catchUp(self: *ScrollbackSearch, s: *TerminalSearch, active_dirty: bool) !void {
    const t = &self.terminal;
    s.feed(t, active_dirty);
    if (s.activeScreenSearch() == null) return error.SearchInitializationFailed;
    while (!s.isComplete()) {
        switch (s.tick()) {
            .progress => {},
            .blocked => s.feed(t, false),
            .complete => if (!s.isComplete()) return error.SearchDidNotComplete,
        }
    }
    std.mem.doNotOptimizeAway((try s.viewportMatches()).len);
}

/// Feed the corpus in the same 64 KiB chunks used by the real IO thread.
fn loadCorpus(self: *ScrollbackSearch) !void {
    const data_file = try options.dataFile(self.opts.data) orelse return;
    defer data_file.close(global.io());

    var stream = self.terminal.vtStream();
    defer stream.deinit();

    var read_buf: [64 * 1024]u8 align(std.atomic.cache_line) = undefined;
    var file_reader = data_file.reader(global.io(), &read_buf);
    const reader = &file_reader.interface;

    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&buf) catch
            return file_reader.err orelse error.ReadFailed;
        if (n == 0) return;
        stream.nextSlice(buf[0..n]);
    }
}

/// Always search the primary screen because it owns the scrollback.
fn screen(self: *ScrollbackSearch) *Screen {
    return self.terminal.screens.get(.primary).?;
}

const Stats = struct {
    matches: usize = 0,
    total_ns: u64 = 0,
    feed_ns: u64 = 0,
    max_feed_ns: u64 = 0,
    feeds: usize = 0,
};

/// Run one complete search for `report`. This is `ScreenSearch.searchAll`
/// with each feed timed.
fn search(self: *ScrollbackSearch, needle: []const u8) !Stats {
    var stats: Stats = .{};
    const start = now();

    var s: ScreenSearch = try .init(self.alloc, self.screen(), needle);
    defer s.deinit();

    while (true) {
        s.tick() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SearchComplete => break,
            error.FeedRequired => {
                const feed_start = now();
                try s.feed();
                const ns = elapsed(feed_start);
                stats.feed_ns += ns;
                stats.max_feed_ns = @max(stats.max_feed_ns, ns);
                stats.feeds += 1;
            },
        };
    }

    stats.matches = s.matchesLen();
    stats.total_ns = elapsed(start);
    return stats;
}

fn now() std.Io.Timestamp {
    return .now(global.io(), .awake);
}

fn elapsed(start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(now()).nanoseconds);
}

fn stepNoop(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    std.mem.doNotOptimizeAway(&self.terminal);
}

fn stepTyping(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        for (1..self.opts.needle.len + 1) |len| {
            var s = ScreenSearch.init(
                self.alloc,
                self.screen(),
                self.opts.needle[0..len],
            ) catch return error.BenchmarkFailed;
            defer s.deinit();
            s.searchAll() catch return error.BenchmarkFailed;
            std.mem.doNotOptimizeAway(s.matchesLen());
        }
    }
}

fn stepReport(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        for (1..self.opts.needle.len + 1) |len| {
            const needle = self.opts.needle[0..len];
            const stats = self.search(needle) catch return error.BenchmarkFailed;
            std.debug.print(
                "scrollback-search needle=\"{s}\" matches={d} total_us={d} " ++
                    "feed_us={d} feeds={d} max_feed_us={d}\n",
                .{
                    needle,
                    stats.matches,
                    stats.total_ns / std.time.ns_per_us,
                    stats.feed_ns / std.time.ns_per_us,
                    stats.feeds,
                    stats.max_feed_ns / std.time.ns_per_us,
                },
            );
        }
    }
}

fn stepCompletedFeed(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    const s = &self.prepared.screen;
    for (0..self.opts.loops) |_| {
        self.writeLine() catch return error.BenchmarkFailed;
        s.feed() catch return error.BenchmarkFailed;
        std.mem.doNotOptimizeAway(s.matchesLen());
    }
}

fn stepNavigate(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    const s = &self.prepared.screen;
    const loops = self.opts.loops;
    const forward = loops - loops / 2;
    for (0..loops) |i| {
        const selected = s.select(if (i < forward) .next else .prev) catch
            return error.BenchmarkFailed;
        std.mem.doNotOptimizeAway(selected);
    }
}

fn stepLive(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        for (0..self.opts.@"live-lines") |_| {
            self.writeLine() catch return error.BenchmarkFailed;
        }
        self.catchUp(&self.prepared.terminal, self.opts.@"live-lines" > 0) catch
            return error.BenchmarkFailed;
    }
}

fn stepEdit(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackSearch = @ptrCast(@alignCast(ptr));
    const needle = self.opts.needle;
    const utf8 = std.unicode.Utf8View.initUnchecked(needle);
    var active: ?TerminalSearch = null;
    defer if (active) |*s| s.deinit(&self.terminal);
    for (0..self.opts.loops) |_| {
        var it = utf8.iterator();
        var len: usize = 0;
        while (it.nextCodepointSlice()) |cp| {
            len += cp.len;
            self.changeNeedle(&active, needle[0..len]) catch return error.BenchmarkFailed;
        }
        while (len > 0) {
            len -= 1;
            while ((needle[len] & 0xc0) == 0x80) len -= 1;
            self.changeNeedle(&active, needle[0..len]) catch return error.BenchmarkFailed;
        }
    }
}

fn changeNeedle(self: *ScrollbackSearch, active: *?TerminalSearch, needle: []const u8) !void {
    if (active.*) |*s| s.deinit(&self.terminal);
    active.* = null;
    if (needle.len == 0) return;
    active.* = try .init(self.alloc, needle);
    try self.catchUp(&active.*.?, false);
}

test ScrollbackSearch {
    const testing = std.testing;
    const impl: *ScrollbackSearch = try .create(testing.allocator, .{});
    defer impl.destroy(testing.allocator);

    const bench = impl.benchmark();
    _ = try bench.run(.once);
}

test "ScrollbackSearch interactive modes" {
    const testing = std.testing;
    for ([_]Mode{ .@"completed-feed", .navigate, .live, .edit }) |mode| {
        const impl: *ScrollbackSearch = try .create(testing.allocator, .{
            .mode = mode,
            .needle = if (mode == .edit) "érror" else "error",
            .loops = 3,
            .@"live-lines" = 2,
            .@"terminal-rows" = 4,
            .@"terminal-cols" = 40,
            .@"max-scrollback" = 1_000_000,
        });
        defer impl.destroy(testing.allocator);

        {
            var stream = impl.terminal.vtStream();
            defer stream.deinit();
            for (0..1000) |_| stream.nextSlice("an error or érror\r\n");
        }
        try impl.prepareSearch();
        const bench = impl.benchmark();
        try bench.vtable.stepFn(bench.ptr);
        switch (mode) {
            .@"completed-feed" => {
                try testing.expect(impl.prepared.screen.state.isComplete());
                try testing.expectEqual(1000, impl.prepared.screen.matchesLen());
            },
            .navigate => {
                try testing.expect(impl.prepared.screen.selectedMatch() != null);
                try testing.expectEqual(0, impl.prepared.screen.selected.?.idx);
            },
            .live => {
                const s = &impl.prepared.terminal;
                try testing.expect(s.isComplete());
                try testing.expectEqual(1006, s.activeScreenSearch().?.matchesLen());
            },
            .edit => {},
            else => unreachable,
        }
    }
}

test "ScrollbackSearch finds matches in scrollback" {
    const testing = std.testing;
    const impl: *ScrollbackSearch = try .create(testing.allocator, .{
        .@"terminal-rows" = 4,
        .@"terminal-cols" = 40,
        .@"max-scrollback" = 1_000_000,
    });
    defer impl.destroy(testing.allocator);

    var stream = impl.terminal.vtStream();
    defer stream.deinit();
    for (0..1000) |_| stream.nextSlice("an error here\r\n");

    const stats = try impl.search("error");
    try testing.expectEqual(1000, stats.matches);
    try testing.expect(stats.feeds > 0);
}
