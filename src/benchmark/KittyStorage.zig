//! Benchmarks Kitty graphics storage and render-state updates. Image and
//! placement fixtures are built before timing starts.
//!
//! ## Modes
//!
//! * `noop` builds the animation fixture but takes no measurements other
//!   than the overhead of running an empty step.
//! * `animation-tick` loads `--images` static images and one placed, running
//!   animation with `--frames` frames. A fake clock jumps to the next
//!   renderer deadline on every tick.
//! * `evict` fills a byte limit with `--images` small, unplaced images. Each
//!   transmission through the graphics executor adds one image and must
//!   evict one victim.
//! * `delete-one` deletes a single placement by image and placement ID and
//!   adds it back. The rest of the `--placements` fixture stays in storage.
//! * `virtual-roots` builds `--placements` virtual roots with one relative
//!   child each. The grid limits how many roots have visible placeholder
//!   runs. Updates alternate dirtying a row with scrolling up or down one
//!   row. On a one-row terminal, every update dirties the only row.
//!
//! ## Examples
//!
//!     ghostty-bench +kitty-storage --mode=animation-tick --images=10000 --frames=32 --loops=5000
//!     ghostty-bench +kitty-storage --mode=virtual-roots --placements=800 --terminal-cols=120 --terminal-rows=40
const KittyStorage = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const terminal = @import("../terminal/main.zig");
const Terminal = terminal.Terminal;
const gfx = terminal.kitty.graphics;
const graphics_enabled = @import("terminal_options").kitty_graphics;
const global = @import("../global.zig");
const Benchmark = @import("Benchmark.zig");

const log = std.log.scoped(.@"kitty-storage-bench");
const pixels = "\x20\x80\xff\xff\xff\x80\x20\xff";
const frame_pixels = "\xff\x80\x20\xff\x20\x80\xff\xff";

alloc: Allocator,
opts: Options,
term: Terminal,
render_state: terminal.RenderState = .empty,
next_image_id: u32 = 0,
now_ms: u64 = 0,
next_delay_ms: u64 = 0,
render_phase: u2 = 0,

pub const Options = struct {
    mode: Mode = .@"animation-tick",

    /// Number of images in the fixture, excluding the animated image.
    images: u32 = 1024,

    /// Fixed placement count for `delete-one`, or virtual root count
    /// for `virtual-roots`.
    placements: u32 = 512,

    /// Total animation frames, including the base image.
    frames: u32 = 16,
    loops: u32 = 1000,
    @"terminal-rows": u16 = 24,
    @"terminal-cols": u16 = 80,
};

pub const Mode = enum {
    noop,
    @"animation-tick",
    evict,
    @"delete-one",
    @"virtual-roots",
};

pub fn create(alloc: Allocator, opts: Options) !*KittyStorage {
    if (comptime !graphics_enabled) return error.KittyGraphicsDisabled;
    if (opts.loops == 0) return error.InvalidValue;
    switch (opts.mode) {
        .noop, .@"animation-tick" => {
            if (opts.images == std.math.maxInt(u32) or opts.frames < 2)
                return error.InvalidValue;
        },
        .evict => if (opts.images == 0 or opts.images == std.math.maxInt(u32))
            return error.InvalidValue,
        .@"delete-one" => if (opts.images == 0 or opts.placements == 0)
            return error.InvalidValue,
        .@"virtual-roots" => {
            // Placeholder colors carry 24-bit IDs without extra diacritics.
            if (opts.images == 0 or opts.placements == 0 or
                opts.placements > std.math.maxInt(u24)) return error.InvalidValue;
        },
    }

    const ptr = try alloc.create(KittyStorage);
    errdefer alloc.destroy(ptr);
    ptr.* = .{
        .alloc = alloc,
        .opts = opts,
        .term = try .init(global.io(), alloc, .{
            .rows = opts.@"terminal-rows",
            .cols = opts.@"terminal-cols",
        }),
    };
    return ptr;
}

pub fn destroy(self: *KittyStorage, alloc: Allocator) void {
    self.render_state.deinit(alloc);
    self.term.deinit(alloc);
    alloc.destroy(self);
}

pub fn benchmark(self: *KittyStorage) Benchmark {
    if (comptime !graphics_enabled) unreachable;
    return .init(self, .{
        .setupFn = setup,
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .@"animation-tick" => stepAnimation,
            .evict => stepEvict,
            .@"delete-one" => stepDelete,
            .@"virtual-roots" => stepVirtual,
        },
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *KittyStorage = @ptrCast(@alignCast(ptr));
    self.render_state.deinit(self.alloc);
    self.render_state = .empty;
    self.term.fullReset();
    self.term.width_px = @as(u32, self.term.cols) * 10;
    self.term.height_px = @as(u32, self.term.rows) * 10;
    self.prepare() catch |err| {
        log.warn("failed to prepare Kitty storage benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };
}

fn prepare(self: *KittyStorage) !void {
    const opts = self.opts;
    const image_count = if (opts.mode == .@"virtual-roots")
        @min(opts.images, opts.placements)
    else
        opts.images;
    const frames = switch (opts.mode) {
        .noop, .@"animation-tick" => opts.frames,
        else => 0,
    };
    const image_and_frame_count = try std.math.add(usize, image_count, frames);
    const limit = try std.math.mul(usize, image_and_frame_count, pixels.len);
    self.term.setKittyGraphicsSizeLimit(self.alloc, limit);

    for (0..image_count) |i| try self.transmit(@intCast(i + 1));

    switch (opts.mode) {
        .noop, .@"animation-tick" => try self.prepareAnimation(image_count + 1),
        .evict => self.next_image_id = image_count + 1,
        .@"delete-one" => for (0..opts.placements) |i| {
            try self.addFixedPlacement(@intCast(i % image_count + 1), @intCast(i + 1));
        },
        .@"virtual-roots" => try self.prepareVirtual(image_count),
    }
}

fn execute(self: *KittyStorage, cmd: gfx.Command) !?gfx.Response {
    const response = gfx.execute(global.io(), self.alloc, &self.term, &cmd);
    if (response) |r| {
        if (!r.ok()) return error.KittyCommandFailed;
    }
    return response;
}

fn transmit(self: *KittyStorage, image_id: u32) !void {
    _ = (try self.execute(.{
        .control = .{ .transmit = .{ .image_id = image_id, .width = 2, .height = 1 } },
        .data = pixels,
    })) orelse return error.KittyCommandFailed;
}

fn addFixedPlacement(self: *KittyStorage, image_id: u32, placement_id: u32) !void {
    const screen = self.term.screens.active;
    const pin = try screen.pages.trackPin(screen.cursor.page_pin.*);
    errdefer screen.pages.untrackPin(pin);
    try screen.kitty_images.addPlacement(global.io(), self.alloc, screen, image_id, placement_id, .{
        .location = .{ .pin = pin },
        .columns = 1,
        .rows = 1,
    });
}

fn prepareAnimation(self: *KittyStorage, image_id: u32) !void {
    try self.transmit(image_id);
    try self.addFixedPlacement(image_id, 1);
    for (1..self.opts.frames) |i| {
        _ = (try self.execute(.{
            .control = .{ .transmit_animation_frame = .{
                .transmission = .{ .image_id = image_id, .width = 2, .height = 1 },
                .gap_ms = @intCast(10 + i % 7),
                .composition_mode = .overwrite,
            } },
            .data = if (i % 2 == 0) pixels else frame_pixels,
        })) orelse return error.KittyCommandFailed;
    }
    _ = try self.execute(.{ .control = .{ .control_animation = .{
        .image_id = image_id,
        .frame = 1,
        .gap_ms = 10,
        .action = .run,
    } } });

    self.now_ms = 0;
    self.next_delay_ms = self.term.screens.active.kitty_images.animationTick(global.io(), 0) orelse
        return error.KittyCommandFailed;
}

fn idColor(id: u32) terminal.color.RGB {
    return .{ .r = @truncate(id >> 16), .g = @truncate(id >> 8), .b = @truncate(id) };
}

fn prepareVirtual(self: *KittyStorage, image_count: u32) !void {
    const screen = self.term.screens.active;
    self.term.modes.set(.grapheme_cluster, true);
    self.term.modes.set(.wraparound, false);

    // Leave one row in scrollback so the viewport can move in either
    // direction without writing more terminal content in the benchmark.
    if (self.term.rows > 1) {
        screen.cursorAbsolute(0, self.term.rows - 1);
        try self.term.index();
    }

    const io = global.io();
    const storage = &screen.kitty_images;
    const run_width = @min(2, self.term.cols);
    const runs_per_row = self.term.cols / run_width;
    for (0..self.opts.placements) |i| {
        const image_id: u32 = @intCast(i % image_count + 1);
        const parent_id: u32 = @intCast(i + 1);
        try storage.addPlacement(io, self.alloc, screen, image_id, parent_id, .{
            .location = .virtual,
            .columns = run_width,
            .rows = 1,
        });
        try storage.addPlacement(io, self.alloc, screen, image_id, parent_id + self.opts.placements, .{
            .location = .{ .relative = .{
                .parent = .{
                    .image_id = image_id,
                    .placement_id = .{ .tag = .external, .id = parent_id },
                },
                .horizontal_offset = 0,
                .vertical_offset = 0,
            } },
            .columns = 1,
            .rows = 1,
            .z = 1,
        });

        const row = i / runs_per_row;
        if (row >= self.term.rows) continue;
        const col = (i % runs_per_row) * run_width;
        screen.cursorAbsolute(@intCast(col), @intCast(row));
        try self.term.setAttribute(.{ .direct_color_fg = idColor(image_id) });
        try self.term.setAttribute(.{ .underline_color = idColor(parent_id) });
        try self.term.printString(if (run_width == 1)
            "\u{10EEEE}"
        else
            "\u{10EEEE}\u{10EEEE}");
    }
    try self.term.setAttribute(.{ .unset = {} });
    self.render_phase = 0;
    try self.render_state.update(self.alloc, &self.term);
}

fn stepNoop(_: *anyopaque) Benchmark.Error!void {}

fn stepAnimation(ptr: *anyopaque) Benchmark.Error!void {
    const self: *KittyStorage = @ptrCast(@alignCast(ptr));
    const io = global.io();
    const storage = &self.term.screens.active.kitty_images;
    for (0..self.opts.loops) |_| {
        self.now_ms += self.next_delay_ms;
        self.next_delay_ms = storage.animationTick(io, self.now_ms) orelse
            return error.BenchmarkFailed;
    }
}

fn stepEvict(ptr: *anyopaque) Benchmark.Error!void {
    const self: *KittyStorage = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        const id = self.next_image_id;
        self.transmit(id) catch return error.BenchmarkFailed;
        self.next_image_id = if (id == std.math.maxInt(u32)) 1 else id + 1;
    }
}

fn stepDelete(ptr: *anyopaque) Benchmark.Error!void {
    const self: *KittyStorage = @ptrCast(@alignCast(ptr));
    const io = global.io();
    const storage = &self.term.screens.active.kitty_images;
    for (0..self.opts.loops) |_| {
        storage.delete(io, self.alloc, &self.term, .{ .id = .{ .image_id = 1, .placement_id = 1 } });
        self.addFixedPlacement(1, 1) catch return error.BenchmarkFailed;
    }
}

fn stepVirtual(ptr: *anyopaque) Benchmark.Error!void {
    const self: *KittyStorage = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        switch (if (self.term.rows > 1) self.render_phase else 0) {
            0, 2 => self.term.screens.active.pages.pin(.{ .active = .{ .x = 0, .y = 0 } }).?.markDirty(),
            1 => self.term.scrollViewport(.{ .delta = -1 }),
            3 => self.term.scrollViewport(.{ .delta = 1 }),
        }
        self.render_phase +%= 1;
        self.render_state.update(self.alloc, &self.term) catch return error.BenchmarkFailed;
    }
}

test "KittyStorage benchmark modes" {
    if (comptime !graphics_enabled) return error.SkipZigTest;
    const testing = std.testing;
    for (std.enums.values(Mode)) |mode| {
        const impl = try create(testing.allocator, .{
            .mode = mode,
            .images = 3,
            .placements = 4,
            .frames = 3,
            .loops = 2,
            .@"terminal-rows" = 3,
            .@"terminal-cols" = 4,
        });
        defer impl.destroy(testing.allocator);
        _ = try impl.benchmark().run(.once);

        const storage = &impl.term.screens.active.kitty_images;
        switch (mode) {
            .noop => try testing.expectEqual(0, storage.imageById(4).?.animation.?.current_index),
            .@"animation-tick" => try testing.expectEqual(2, storage.imageById(4).?.animation.?.current_index),
            .evict => {
                try testing.expectEqual(3, storage.images.count());
                try testing.expectEqual(storage.total_limit, storage.total_bytes);
                try testing.expect(storage.imageById(1) == null);
                try testing.expect(storage.imageById(2) == null);
                try testing.expect(storage.imageById(5) != null);
            },
            .@"delete-one" => {
                try testing.expectEqual(4, storage.placements.count());
                try testing.expectEqual(2, storage.imageById(1).?.metadata.placement_count);
            },
            .@"virtual-roots" => {
                var virtual: usize = 0;
                var relative: usize = 0;
                var placements = impl.render_state.imagePlacementIterator();
                while (placements.next()) |placement| {
                    try testing.expect(placement.y > 0);
                    switch (placement.protocol.kitty.kind) {
                        .virtual => {
                            try testing.expectEqual(2, placement.cols);
                            virtual += 1;
                        },
                        .relative => relative += 1,
                        .fixed => return error.TestUnexpectedResult,
                    }
                }
                try testing.expectEqual(4, virtual);
                try testing.expectEqual(4, relative);
            },
        }
    }
}
