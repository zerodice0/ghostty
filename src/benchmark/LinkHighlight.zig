//! Benchmarks renderer link highlighting and mouse-position link detection.
//! Replay a pre-generated VT stream with `--data`. Replay, regex compilation,
//! and the render snapshot are outside the timed step. Use `--loops=0` to
//! measure setup without performing any lookups.
//!
//! ## Modes
//!
//! * `noop`: prepare the terminal and snapshot without measuring link work.
//! * `string`: build viewport text and its byte-to-cell map.
//! * `regex-hover`: highlight the default URL/path rule with Ctrl/Super held,
//!   advancing one cell per loop in row-major order and wrapping at the end.
//! * `regex-static`: run the same matcher without moving the mouse or using
//!   the renderer's unchanged-mouse shortcut.
//! * `regex-output`: print a new line and update the snapshot before matching.
//! * `osc8`: find the matching OSC 8 cells under the fixed mouse position.
//! * `link-at-pin`: search the logical line on the active screen for a link
//!   containing the mouse pin, advancing as in `regex-hover`.
//!
//! `--mouse-x` and `--mouse-y` are zero-based and default to the top left.
//! For `osc8`, point them at the text of an OSC 8 hyperlink in the corpus.
const LinkHighlight = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const Config = @import("../config/Config.zig");
const input = @import("../input.zig");
const linkpkg = @import("../renderer/link.zig");
const LinkSet = linkpkg.Set;
const terminalpkg = @import("../terminal/main.zig");
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const Terminal = terminalpkg.Terminal;
const RenderState = terminalpkg.RenderState;
const Coordinate = terminalpkg.Coordinate;
const global = @import("../global.zig");

const log = std.log.scoped(.@"link-highlight-bench");
const mouse_mods = input.ctrlOrSuper(.{});

alloc: Allocator,
opts: Options,
terminal: Terminal,
render_state: RenderState = .empty,
links: ?LinkSet,
link_cache: linkpkg.Cache = .{},
mouse: Coordinate = .{},

pub const Options = struct {
    _arena: ?std.heap.ArenaAllocator = null,

    mode: Mode = .noop,
    data: ?[]const u8 = null,
    @"terminal-rows": u16 = 80,
    @"terminal-cols": u16 = 120,
    @"max-scrollback": usize = 50_000_000,
    @"mouse-x": u16 = 0,
    @"mouse-y": u16 = 0,
    /// Hold the modifiers that activate links in `link-at-pin`.
    @"mouse-mods": bool = true,
    loops: u32 = 1,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    noop,
    string,
    @"regex-hover",
    @"regex-static",
    @"regex-output",
    osc8,
    @"link-at-pin",
};

pub fn create(alloc: Allocator, opts: Options) !*LinkHighlight {
    const ptr = try alloc.create(LinkHighlight);
    errdefer alloc.destroy(ptr);

    var terminal: Terminal = try .init(global.io(), alloc, .{
        .rows = opts.@"terminal-rows",
        .cols = opts.@"terminal-cols",
        .max_scrollback_bytes = opts.@"max-scrollback",
    });
    errdefer terminal.deinit(alloc);

    const links: ?LinkSet = switch (opts.mode) {
        .@"regex-hover", .@"regex-static", .@"regex-output", .@"link-at-pin" => links: {
            var config = try Config.default(alloc);
            defer config.deinit();
            break :links try LinkSet.fromConfig(alloc, config.link.links.items);
        },
        else => null,
    };

    ptr.* = .{
        .alloc = alloc,
        .opts = opts,
        .terminal = terminal,
        .links = links,
    };
    return ptr;
}

pub fn destroy(self: *LinkHighlight, alloc: Allocator) void {
    if (self.links) |*links| links.deinit(alloc);
    self.link_cache.deinit(alloc);
    self.render_state.deinit(alloc);
    self.terminal.deinit(alloc);
    alloc.destroy(self);
}

pub fn benchmark(self: *LinkHighlight) Benchmark {
    return .init(self, .{
        .setupFn = setup,
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .string => stepString,
            .@"regex-hover" => stepRegexHover,
            .@"regex-static" => stepRegexStatic,
            .@"regex-output" => stepRegexOutput,
            .osc8 => stepOsc8,
            .@"link-at-pin" => stepLinkAtPin,
        },
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    self.render_state.deinit(self.alloc);
    self.render_state = .empty;
    self.render_state.reuse_rows = self.opts.mode == .@"regex-output";
    self.link_cache.invalidate();
    self.terminal.fullReset();

    self.loadCorpus() catch |err| {
        log.warn("failed to replay link highlight corpus err={}", .{err});
        return error.BenchmarkFailed;
    };
    self.terminal.scrollViewport(.{ .bottom = {} });
    self.render_state.update(self.alloc, &self.terminal) catch |err| {
        log.warn("failed to build link highlight render snapshot err={}", .{err});
        return error.BenchmarkFailed;
    };
    self.link_cache.observe(&self.render_state);
    self.render_state.dirty = .false;
    self.mouse = .{ .x = self.opts.@"mouse-x", .y = self.opts.@"mouse-y" };
    if (self.mouse.x >= self.render_state.cols or self.mouse.y >= self.render_state.rows) {
        log.warn("mouse position is outside the viewport x={} y={}", .{ self.mouse.x, self.mouse.y });
        return error.BenchmarkFailed;
    }
}

fn loadCorpus(self: *LinkHighlight) !void {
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

fn nextMouse(self: *LinkHighlight) Coordinate {
    const mouse = self.mouse;
    self.mouse.x += 1;
    if (self.mouse.x == self.render_state.cols) {
        self.mouse.x = 0;
        self.mouse.y += 1;
        if (self.mouse.y == self.render_state.rows) self.mouse.y = 0;
    }
    return mouse;
}

fn stepNoop(_: *anyopaque) Benchmark.Error!void {}

fn stepString(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        var builder: std.Io.Writer.Allocating = .init(self.alloc);
        defer builder.deinit();
        var map: RenderState.StringMap = .empty;
        defer map.deinit(self.alloc);
        self.render_state.string(&builder.writer, .{
            .alloc = self.alloc,
            .map = &map,
        }) catch return error.BenchmarkFailed;
        std.mem.doNotOptimizeAway(builder.writer.buffered());
        std.mem.doNotOptimizeAway(map.items);
    }
}

fn regexCells(self: *LinkHighlight, mouse: Coordinate) !RenderState.CellSet {
    var cells: RenderState.CellSet = .empty;
    errdefer cells.deinit(self.alloc);
    try self.links.?.renderCellMap(self.alloc, &self.link_cache, &cells, &self.render_state, mouse, mouse_mods);
    return cells;
}

fn stepRegexHover(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    return self.stepRegex(true);
}

fn stepRegexStatic(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    return self.stepRegex(false);
}

fn stepRegexOutput(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    var stream = self.terminal.vtStream();
    defer stream.deinit();

    for (0..self.opts.loops) |i| {
        var buf: [64]u8 = undefined;
        const line = std.mem.print(&buf, "https://example.org/{x}", .{i}) catch unreachable;
        stream.nextSlice("\r\n");
        stream.nextSlice(line[line.len - @min(line.len, self.render_state.cols) ..]);
        self.render_state.update(self.alloc, &self.terminal) catch return error.BenchmarkFailed;
        self.link_cache.observe(&self.render_state);
        self.render_state.dirty = .false;

        var cells = self.regexCells(self.mouse) catch return error.BenchmarkFailed;
        defer cells.deinit(self.alloc);
        std.mem.doNotOptimizeAway(cells.keys());
    }
}

fn stepRegex(self: *LinkHighlight, comptime moving: bool) Benchmark.Error!void {
    for (0..self.opts.loops) |_| {
        const mouse = if (moving) self.nextMouse() else self.mouse;
        var cells = self.regexCells(mouse) catch return error.BenchmarkFailed;
        defer cells.deinit(self.alloc);
        std.mem.doNotOptimizeAway(cells.keys());
    }
}

fn stepOsc8(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        var cells = self.render_state.linkCells(self.alloc, self.mouse) catch
            return error.BenchmarkFailed;
        defer cells.deinit(self.alloc);
        std.mem.doNotOptimizeAway(cells.keys());
    }
}

// Mirror Surface.linkAtPin's lookup without pulling in a Surface.
fn linkAtPin(self: *const LinkHighlight, screen: *terminalpkg.Screen, pin: terminalpkg.Pin) !?terminalpkg.Selection {
    const links = self.links.?.links;
    const mods: input.Mods = if (self.opts.@"mouse-mods") mouse_mods else .{};
    for (links) |link| switch (link.highlight) {
        .always, .hover => break,
        .always_mods, .hover_mods => |v| if (v.equal(mods)) break,
    } else return null;

    const line = screen.selectLine(.{
        .pin = pin,
        .whitespace = null,
        .semantic_prompt_boundary = true,
    }) orelse return null;
    const strmap = try screen.selectionStringMap(self.alloc, .{ .sel = line, .trim = false });
    defer strmap.deinit(self.alloc);

    for (links) |link| {
        switch (link.highlight) {
            .always, .hover => {},
            .always_mods, .hover_mods => |v| if (!v.equal(mods)) continue,
        }
        var it = strmap.searchIterator(link.regex);
        while (try it.next()) |value| {
            var match = value;
            defer match.deinit();
            const sel = match.selection();
            if (sel.contains(screen, pin)) return sel;
        }
    }
    return null;
}

fn stepLinkAtPin(ptr: *anyopaque) Benchmark.Error!void {
    const self: *LinkHighlight = @ptrCast(@alignCast(ptr));
    const screen = self.terminal.screens.active;
    for (0..self.opts.loops) |_| {
        const pin = screen.pages.pin(.{ .active = self.nextMouse() }) orelse continue;
        std.mem.doNotOptimizeAway(self.linkAtPin(screen, pin) catch return error.BenchmarkFailed);
    }
}

test LinkHighlight {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    try oni.testing.ensureInit();

    var dir = testing.tmpDir(.{});
    defer dir.cleanup();

    const cols = 24;
    const url = "https://example.org/x";
    const prefix = "prefix ";
    const data = url ++ "\r\n" ++ url ++ "\r\n" ++ prefix ++ url ++ " tail\r\n" ++
        "\x1b]8;;https://example.org/osc8\x1b\\OSC\x1b]8;;\x1b\\";
    try dir.dir.writeFile(io, .{ .sub_path = "data.vt", .data = data });
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir_path = path_buf[0..try dir.dir.realPath(io, &path_buf)];
    const path = try std.fs.path.join(alloc, &.{ dir_path, "data.vt" });
    defer alloc.free(path);

    const wrapped_mouse: Coordinate = .{ .x = cols - 1, .y = 2 };
    const osc8_mouse: Coordinate = .{ .x = 0, .y = 4 };
    for (std.enums.values(Mode)) |mode| {
        const mouse = if (mode == .osc8) osc8_mouse else wrapped_mouse;
        const impl = try create(alloc, .{
            .mode = mode,
            .data = path,
            .@"terminal-rows" = 6,
            .@"terminal-cols" = cols,
            .@"mouse-x" = mouse.x,
            .@"mouse-y" = @intCast(mouse.y),
            .loops = 1,
        });
        defer impl.destroy(alloc);

        _ = try impl.benchmark().run(.once);
        switch (mode) {
            .@"regex-hover" => {
                var cells = try impl.regexCells(wrapped_mouse);
                defer cells.deinit(alloc);
                try testing.expectEqual(url.len, cells.count());
                for (prefix.len..prefix.len + url.len) |i| {
                    try testing.expect(cells.contains(.{
                        .x = @intCast(i % cols),
                        .y = @intCast(wrapped_mouse.y + i / cols),
                    }));
                }
                try testing.expect(impl.mouse.eql(.{ .x = 0, .y = 3 }));
            },
            .@"regex-output" => {
                var cells = try impl.regexCells(.{ .x = 0, .y = 5 });
                defer cells.deinit(alloc);
                try testing.expectEqual("https://example.org/0".len, cells.count());
            },
            .osc8 => {
                var cells = try impl.render_state.linkCells(alloc, osc8_mouse);
                defer cells.deinit(alloc);
                try testing.expectEqual(3, cells.count());
                for (0..3) |x| {
                    try testing.expect(cells.contains(.{ .x = @intCast(x), .y = osc8_mouse.y }));
                }
            },
            .@"link-at-pin" => {
                const screen = impl.terminal.screens.active;
                const url_pin = screen.pages.pin(.{ .active = wrapped_mouse }).?;
                const plain_pin = screen.pages.pin(.{ .active = .{ .x = 0, .y = wrapped_mouse.y } }).?;
                try testing.expect((try impl.linkAtPin(screen, url_pin)) != null);
                try testing.expect((try impl.linkAtPin(screen, plain_pin)) == null);
            },
            else => {},
        }
    }
}
