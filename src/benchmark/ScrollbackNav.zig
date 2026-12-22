//! Benchmarks navigation and history maintenance on the primary screen.
//! Replay a pre-generated VT stream with `--data`. Input, terminal setup,
//! and optional `--compress` of cold scrollback are outside the timed step.
//! Use the same corpus, dimensions, and scrollback limit for comparisons.
//!
//! ## Modes
//!
//! * `noop`: replay the corpus without navigating or modifying history.
//! * `prompt`: jump backward one prompt at a time, then forward, returning
//!   to the live screen. Use a corpus with OSC 133 prompt marks.
//! * `absolute`: make 1,024 seeded absolute row seeks per loop, reading the
//!   scrollbar after each seek as a scrollbar drag does.
//! * `row`: move from the live screen to the top one row at a time, reading
//!   the scrollbar after each move.
//! * `select-all`: find the endpoints of a full-screen selection.
//! * `erase-history`: send `CSI 3 J` once, keeping the visible screen.
//! * `reset`: call `Terminal.fullReset` once with the seeded history.
//! * `lower-limit`: reduce the nonzero byte limit to one byte once, letting
//!   the terminal enforce its minimum page allowance and prune old pages.
//!
//! `--loops` repeats the navigation and selection modes only. In the last
//! three modes, each run rebuilds history during setup, never in the step.
const ScrollbackNav = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminalpkg = @import("../terminal/main.zig");
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const Terminal = terminalpkg.Terminal;
const Screen = terminalpkg.Screen;
const global = @import("../global.zig");

const log = std.log.scoped(.@"scrollback-nav-bench");

opts: Options,
terminal: Terminal,
history_rows: usize = 0,
absolute_targets: [1024]usize = undefined,
erase_stream: terminalpkg.TerminalStream = undefined,

pub const Options = struct {
    _arena: ?std.heap.ArenaAllocator = null,

    mode: Mode = .noop,
    data: ?[]const u8 = null,
    @"terminal-rows": u16 = 80,
    @"terminal-cols": u16 = 120,
    @"max-scrollback": usize = 50_000_000,
    compress: bool = false,
    loops: u32 = 1,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    noop,
    prompt,
    absolute,
    row,
    @"select-all",
    @"erase-history",
    reset,
    @"lower-limit",
};

pub fn create(alloc: Allocator, opts: Options) !*ScrollbackNav {
    const ptr = try alloc.create(ScrollbackNav);
    errdefer alloc.destroy(ptr);

    ptr.* = .{
        .opts = opts,
        .terminal = try .init(global.io(), alloc, .{
            .rows = opts.@"terminal-rows",
            .cols = opts.@"terminal-cols",
            .max_scrollback_bytes = opts.@"max-scrollback",
        }),
    };
    return ptr;
}

pub fn destroy(self: *ScrollbackNav, alloc: Allocator) void {
    self.terminal.deinit(alloc);
    alloc.destroy(self);
}

pub fn benchmark(self: *ScrollbackNav) Benchmark {
    return .init(self, .{
        .setupFn = setup,
        .teardownFn = if (self.opts.mode == .@"erase-history") teardownErase else null,
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .prompt => stepPrompt,
            .absolute => stepAbsolute,
            .row => stepRow,
            .@"select-all" => stepSelectAll,
            .@"erase-history" => stepErase,
            .reset => stepReset,
            .@"lower-limit" => stepLowerLimit,
        },
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    self.terminal.fullReset();
    if (self.opts.mode == .@"lower-limit") {
        self.terminal.setScrollbackMaxBytes(self.opts.@"max-scrollback");
    }

    self.loadCorpus() catch |err| {
        log.warn("failed to prepare scrollback navigation benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };
    _ = self.terminal.switchScreen(.primary) catch |err| {
        log.warn("failed to activate primary screen err={}", .{err});
        return error.BenchmarkFailed;
    };
    self.terminal.scrollViewport(.{ .bottom = {} });

    const pages = &self.terminal.screens.active.pages;
    if (self.opts.compress and pages.compress(.full) == .unsupported) {
        log.warn("scrollback compression is unsupported on this target", .{});
        return error.BenchmarkFailed;
    }

    switch (self.opts.mode) {
        .absolute => {
            const history_rows = pages.scrollbar().offset;
            var prng: std.Random.DefaultPrng = .init(0xB4);
            const random = prng.random();
            for (&self.absolute_targets) |*target| {
                target.* = random.intRangeAtMost(usize, 0, history_rows);
            }
        },
        .row => self.history_rows = pages.scrollbar().offset,
        .@"erase-history" => self.erase_stream = self.terminal.vtStream(),
        else => {},
    }
}

fn loadCorpus(self: *ScrollbackNav) !void {
    const data_file = try options.dataFile(self.opts.data) orelse return;
    defer data_file.close(global.io());

    var stream = self.terminal.vtStream();
    defer stream.deinit();

    var read_buf: [64 * 1024]u8 align(std.atomic.cache_line) = undefined;
    var file_reader = data_file.reader(global.io(), &read_buf);
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = file_reader.interface.readSliceShort(&buf) catch
            return file_reader.err orelse error.ReadFailed;
        if (n == 0) return;
        stream.nextSlice(buf[0..n]);
    }
}

fn stepNoop(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    std.mem.doNotOptimizeAway(&self.terminal);
}

/// A prompt jump may leave the viewport unchanged before either boundary.
fn jumpPrompts(screen: *Screen, delta: isize) void {
    var prev = screen.pages.getTopLeft(.viewport);
    while (true) {
        screen.scroll(.{ .delta_prompt = delta });
        if (delta > 0 and screen.viewportIsBottom()) return;
        const next = screen.pages.getTopLeft(.viewport);
        if (prev.eql(next)) return;
        prev = next;
    }
}

fn stepPrompt(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    const screen = self.terminal.screens.active;
    for (0..self.opts.loops) |_| {
        jumpPrompts(screen, -1);
        screen.scroll(.{ .top = {} });
        jumpPrompts(screen, 1);
        if (!screen.viewportIsBottom()) screen.scroll(.{ .active = {} });
    }
}

fn stepAbsolute(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    const pages = &self.terminal.screens.active.pages;
    for (0..self.opts.loops) |_| {
        for (&self.absolute_targets) |target| {
            self.terminal.scrollViewport(.{ .row = target });
            std.mem.doNotOptimizeAway(pages.scrollbar());
        }
    }
}

fn stepRow(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    const pages = &self.terminal.screens.active.pages;
    for (0..self.opts.loops) |_| {
        self.terminal.scrollViewport(.{ .bottom = {} });
        for (0..self.history_rows) |_| {
            self.terminal.scrollViewport(.{ .delta = -1 });
            std.mem.doNotOptimizeAway(pages.scrollbar());
        }
    }
}

fn stepSelectAll(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    const screen = self.terminal.screens.active;
    for (0..self.opts.loops) |_| std.mem.doNotOptimizeAway(screen.selectAll());
}

fn stepErase(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    self.erase_stream.nextSlice("\x1b[3J");
}

fn teardownErase(ptr: *anyopaque) void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    self.erase_stream.deinit();
}

fn stepReset(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    self.terminal.fullReset();
}

fn stepLowerLimit(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScrollbackNav = @ptrCast(@alignCast(ptr));
    self.terminal.setScrollbackMaxBytes(@min(1, self.opts.@"max-scrollback"));
}

test ScrollbackNav {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();

    const command = "\x1b]133;A\x07$ \x1b]133;B\x07echo x\r\n" ++
        "\x1b]133;C\x07x\r\n\x1b]133;D;0\x07";
    const commands: [512][command.len]u8 = @splat(command.*);
    const data = try std.mem.concat(alloc, u8, &.{
        "header\r\n",
        @ptrCast(&commands),
        "\x1b[?1049h",
    });
    defer alloc.free(data);
    try dir.dir.writeFile(io, .{ .sub_path = "data.vt", .data = data });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try dir.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(alloc, &.{ dir_path, "data.vt" });
    defer alloc.free(path);

    var total_rows: usize = 0;
    for (std.enums.values(Mode)) |mode| {
        const impl = try create(alloc, .{
            .mode = mode,
            .data = path,
            .@"terminal-rows" = 4,
        });
        defer impl.destroy(alloc);

        _ = try impl.benchmark().run(.once);
        try testing.expectEqual(.primary, impl.terminal.screens.active_key);
        const screen = impl.terminal.screens.active;
        const scrollbar = screen.pages.scrollbar();
        switch (mode) {
            .noop => {
                total_rows = scrollbar.total;
                try testing.expect(total_rows > scrollbar.len);
            },
            .prompt => {
                try testing.expectEqual(total_rows - scrollbar.len, scrollbar.offset);
                jumpPrompts(screen, -1);
                try testing.expectEqual(1, screen.pages.scrollbar().offset);
            },
            .absolute => try testing.expectEqual(impl.absolute_targets[impl.absolute_targets.len - 1], scrollbar.offset),
            .row => try testing.expectEqual(0, scrollbar.offset),
            .@"select-all" => try testing.expect(screen.selectAll() != null),
            .@"erase-history" => {
                try testing.expectEqual(scrollbar.len, scrollbar.total);
                try testing.expect(screen.selectAll() != null);
            },
            .reset => {
                try testing.expectEqual(scrollbar.len, scrollbar.total);
                try testing.expect(screen.selectAll() == null);
            },
            .@"lower-limit" => try testing.expect(scrollbar.total < total_rows),
        }
    }
}
