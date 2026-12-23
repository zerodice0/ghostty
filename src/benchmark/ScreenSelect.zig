//! Benchmarks selection endpoint computation without applying the selection.
//! `--data` is replayed before timing. The viewport is placed at the bottom of
//! the primary screen, with `--row-from-bottom=0` denoting the last visible row
//! and `--col=0` the leftmost column.
//!
//! ## Modes
//!
//! * `noop`: prepare the screen without computing any endpoints.
//! * `output`: select a command's output. Use a corpus with OSC 133 marks.
//! * `line`: select the logical line, trimming surrounding whitespace.
//! * `line-semantic`: select the logical line with semantic boundaries and
//!   without trimming whitespace, as a line selection gesture does.
//! * `word`: select a word using the default word boundaries.
//! * `all`: select all screen contents, including scrollback.
//! * `drag-output`: drag from a fixed press cell using the output selection
//!   gesture. Each loop moves the current cell up one visible row, wrapping
//!   from the top to the bottom. Put the press cell on command output.
//!
//! `--loops=0` runs setup only, including the initial press in drag mode.
const ScreenSelect = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminalpkg = @import("../terminal/main.zig");
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const Terminal = terminalpkg.Terminal;
const Selection = terminalpkg.Selection;
const SelectionGesture = terminalpkg.SelectionGesture;
const word_boundaries = &@import("../terminal/selection_codepoints.zig").default_word_boundaries;
const global = @import("../global.zig");

const log = std.log.scoped(.@"screen-select-bench");

// Keep each synthetic pointer at the cell center, away from the autoscroll edges.
const cell_size: u32 = 4;

opts: Options,
terminal: Terminal,
pin: terminalpkg.Pin = undefined,
gesture: SelectionGesture = .init,
drag_row: u32 = undefined,
selection: ?Selection = null,

pub const Options = struct {
    _arena: ?std.heap.ArenaAllocator = null,

    mode: Mode = .noop,
    data: ?[]const u8 = null,
    @"terminal-rows": u16 = 80,
    @"terminal-cols": u16 = 120,
    @"max-scrollback": usize = 50_000_000,
    @"row-from-bottom": u16 = 1,
    col: u16 = 0,
    loops: u32 = 1,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    noop,
    output,
    line,
    @"line-semantic",
    word,
    all,
    @"drag-output",
};

pub fn create(alloc: Allocator, opts: Options) !*ScreenSelect {
    const ptr = try alloc.create(ScreenSelect);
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

pub fn destroy(self: *ScreenSelect, alloc: Allocator) void {
    self.gesture.deinit(&self.terminal);
    self.terminal.deinit(alloc);
    alloc.destroy(self);
}

pub fn benchmark(self: *ScreenSelect) Benchmark {
    return .init(self, .{
        .setupFn = setup,
        .stepFn = if (self.opts.loops == 0) stepNoop else switch (self.opts.mode) {
            .noop => stepNoop,
            .@"drag-output" => stepDragOutput,
            else => stepSelect,
        },
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScreenSelect = @ptrCast(@alignCast(ptr));
    self.gesture.reset(&self.terminal);
    self.selection = null;
    self.terminal.fullReset();

    self.loadCorpus() catch |err| {
        log.warn("failed to prepare screen selection benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };
    _ = self.terminal.switchScreen(.primary) catch |err| {
        log.warn("failed to activate primary screen err={}", .{err});
        return error.BenchmarkFailed;
    };
    self.terminal.scrollViewport(.{ .bottom = {} });

    switch (self.opts.mode) {
        .noop, .all => return,
        else => {},
    }

    const pages = &self.terminal.screens.active.pages;
    if (self.opts.@"row-from-bottom" >= pages.rows) {
        log.warn("--row-from-bottom={d} is outside the {d}-row viewport", .{
            self.opts.@"row-from-bottom", pages.rows,
        });
        return error.BenchmarkFailed;
    }
    const row = pages.rows - 1 - self.opts.@"row-from-bottom";
    self.pin = pages.pin(.{ .viewport = .{ .x = self.opts.col, .y = row } }) orelse {
        log.warn("--col={d} is outside viewport row {d}", .{ self.opts.col, row });
        return error.BenchmarkFailed;
    };

    if (self.opts.mode == .@"drag-output") {
        self.drag_row = row;
        _ = self.gesture.press(&self.terminal, .{
            .time = null,
            .pin = self.pin,
            .xpos = cellCenter(self.opts.col),
            .ypos = cellCenter(row),
            .max_distance = cell_size,
            .repeat_interval = 0,
            .word_boundary_codepoints = word_boundaries,
            .behaviors = &.{ .output, .word, .line },
        }) catch |err| {
            log.warn("failed to prepare output drag err={}", .{err});
            return error.BenchmarkFailed;
        };
    }
}

fn loadCorpus(self: *ScreenSelect) !void {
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

fn stepNoop(_: *anyopaque) Benchmark.Error!void {}

fn stepSelect(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScreenSelect = @ptrCast(@alignCast(ptr));
    const screen = self.terminal.screens.active;
    var selection: ?Selection = null;
    switch (self.opts.mode) {
        .noop, .@"drag-output" => unreachable,
        inline else => |mode| for (0..self.opts.loops) |_| {
            selection = switch (mode) {
                .output => screen.selectOutput(self.pin),
                .line => screen.selectLine(.{ .pin = self.pin }),
                .@"line-semantic" => screen.selectLine(.{
                    .pin = self.pin,
                    .whitespace = null,
                    .semantic_prompt_boundary = true,
                }),
                .word => screen.selectWord(self.pin, word_boundaries),
                .all => screen.selectAll(),
                else => unreachable,
            };
            std.mem.doNotOptimizeAway(selection);
        },
    }
    self.selection = selection;
}

fn cellCenter(index: u32) f64 {
    return @floatFromInt(index * cell_size + cell_size / 2);
}

fn stepDragOutput(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ScreenSelect = @ptrCast(@alignCast(ptr));
    const pages = &self.terminal.screens.active.pages;
    const rows: u32 = pages.rows;
    const col = self.opts.col;
    const xpos = cellCenter(col);
    const geometry: SelectionGesture.Drag.Geometry = .{
        .columns = pages.cols,
        .cell_width = cell_size,
        .padding_left = 0,
        .screen_height = rows * cell_size,
    };
    var row = self.drag_row;
    var selection: ?Selection = null;
    for (0..self.opts.loops) |_| {
        row = if (row == 0) rows - 1 else row - 1;
        const pin = pages.pin(.{ .viewport = .{ .x = col, .y = row } }) orelse
            return error.BenchmarkFailed;
        selection = self.gesture.drag(&self.terminal, .{
            .pin = pin,
            .xpos = xpos,
            .ypos = cellCenter(row),
            .rectangle = false,
            .word_boundary_codepoints = word_boundaries,
            .geometry = geometry,
        });
        std.mem.doNotOptimizeAway(selection);
    }
    self.drag_row = row;
    self.selection = selection;
}

test ScreenSelect {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();

    // The first prompt scrolls into history. The second command has a
    // soft-wrapped line (columns 0–9 and then "kl  ") and a separate line.
    const data = "\x1b]133;A\x07$ \x1b]133;B\x07one\r\n" ++
        "\x1b]133;C\x07earlier\r\n\x1b]133;D;0\x07" ++
        "\x1b]133;A\x07$ \x1b]133;B\x07two\r\n" ++
        "\x1b]133;C\x07abcdefghijkl  \r\nlast\x1b]133;D;0\x07";
    try dir.dir.writeFile(io, .{ .sub_path = "data.vt", .data = data });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try dir.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(alloc, &.{ dir_path, "data.vt" });
    defer alloc.free(path);

    const Point = terminalpkg.Point;
    for (std.enums.values(Mode)) |mode| {
        const impl = try create(alloc, .{
            .mode = mode,
            .data = path,
            .@"terminal-rows" = 5,
            .@"terminal-cols" = 10,
            .@"row-from-bottom" = if (mode == .@"drag-output") 4 else 1,
            .loops = 1,
        });
        defer impl.destroy(alloc);

        _ = try impl.benchmark().run(.once);
        if (mode == .noop) {
            try testing.expectEqual(null, impl.selection);
            continue;
        }
        try testing.expect(impl.selection != null);
        const selection = impl.selection.?;
        const coordinates: struct { start: Point, end: Point } = switch (mode) {
            .output => .{
                .start = .{ .viewport = .{ .x = 0, .y = 2 } },
                .end = .{ .viewport = .{ .x = 3, .y = 4 } },
            },
            .line => .{
                .start = .{ .viewport = .{ .x = 0, .y = 2 } },
                .end = .{ .viewport = .{ .x = 1, .y = 3 } },
            },
            .@"drag-output" => .{
                .start = .{ .viewport = .{ .x = 0, .y = 0 } },
                .end = .{ .viewport = .{ .x = 3, .y = 4 } },
            },
            else => continue,
        };
        const pages = &impl.terminal.screens.active.pages;
        try testing.expectEqual(coordinates.start, pages.pointFromPin(.viewport, selection.start()).?);
        try testing.expectEqual(coordinates.end, pages.pointFromPin(.viewport, selection.end()).?);

        if (mode == .@"drag-output") {
            impl.opts.loops = 0;
            _ = try impl.benchmark().run(.once);
            try testing.expectEqual(null, impl.selection);
            try testing.expectEqual(0, impl.drag_row);
        }
    }
}
