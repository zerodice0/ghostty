const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const oni = @import("oniguruma");
const inputpkg = @import("../input.zig");
const terminal = @import("../terminal/main.zig");
const point = terminal.point;
const RenderState = terminal.RenderState;

/// The link configuration needed for renderers.
pub const Link = struct {
    /// The regular expression to match the link against.
    regex: oni.Regex,

    /// The situations in which the link should be highlighted.
    highlight: inputpkg.Link.Highlight,

    pub fn deinit(self: *Link) void {
        self.regex.deinit();
    }

    /// Returns true if this link's highlight condition matches the given mouse state.
    fn active(
        self: *const Link,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) bool {
        return switch (self.highlight) {
            .always => true,
            .always_mods => |v| mouse_mods.equal(v),
            .hover => mouse_viewport != null,
            .hover_mods => |v| mouse_viewport != null and mouse_mods.equal(v),
        };
    }
};

/// Retained viewport text and matches for one renderer's current link set.
pub const Cache = struct {
    viewport: Viewport = .{},
    scratch: Viewport = .{},
    matches: []Matches = &.{},
    stale: bool = true,

    const Viewport = struct {
        text: std.ArrayList(u8) = .empty,
        map: RenderState.StringMap = .empty,

        fn deinit(self: *Viewport, alloc: Allocator) void {
            self.text.deinit(alloc);
            self.map.deinit(alloc);
        }

        fn rebuild(self: *Viewport, alloc: Allocator, state: *const RenderState) !void {
            var builder = std.Io.Writer.Allocating.fromArrayList(alloc, &self.text);
            defer self.text = builder.toArrayList();
            builder.clearRetainingCapacity();
            self.map.clearRetainingCapacity();
            try state.string(&builder.writer, .{ .alloc = alloc, .map = &self.map });
        }

        fn eql(self: *const Viewport, other: *const Viewport) bool {
            if (!std.mem.eql(u8, self.text.items, other.text.items)) return false;

            // Every byte has a coordinate. Compare coordinates, not padding.
            for (self.map.items, other.map.items) |a, b| {
                if (!a.eql(b)) return false;
            }
            return true;
        }
    };

    const Matches = struct {
        ranges: std.ArrayList(Range) = .empty,
        valid: bool = false,
    };

    const Range = struct {
        start: usize,
        end: usize,

        fn add(
            self: Range,
            alloc: Allocator,
            result: *RenderState.CellSet,
            map: []const point.Coordinate,
            hover: ?point.Coordinate,
        ) Allocator.Error!void {
            const cells = map[self.start..self.end];
            if (hover) |pt| {
                // The map is in row-major order, with repeated coordinates
                // for multibyte cells. Not every (x, y) between the endpoints
                // is present: only unwrapped rows have a newline at x == cols.
                if (lessThan(pt, cells[0]) or lessThan(cells[cells.len - 1], pt)) return;
                var lo: usize = 0;
                var hi: usize = cells.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    const cell = cells[mid];
                    if (cell.eql(pt)) break;
                    if (lessThan(cell, pt)) lo = mid + 1 else hi = mid;
                } else return;
            }

            for (cells) |pt| try result.put(alloc, pt, {});
        }

        fn lessThan(a: point.Coordinate, b: point.Coordinate) bool {
            return if (a.y == b.y) a.x < b.x else a.y < b.y;
        }
    };

    pub fn deinit(self: *Cache, alloc: Allocator) void {
        self.clearMatches(alloc);
        self.viewport.deinit(alloc);
        self.scratch.deinit(alloc);
    }

    /// Discard match ranges when replacing the link set, but keep the viewport.
    pub fn clearMatches(self: *Cache, alloc: Allocator) void {
        for (self.matches) |*matches| matches.ranges.deinit(alloc);
        alloc.free(self.matches);
        self.matches = &.{};
    }

    pub fn invalidate(self: *Cache) void {
        self.stale = true;
    }

    /// Observe every snapshot update before its dirty flag is cleared, even
    /// when no links are active. A resize also marks the snapshot dirty.
    pub fn observe(self: *Cache, state: *const RenderState) void {
        if (state.dirty != .false) self.invalidate();
    }

    fn rebuild(self: *Cache, alloc: Allocator, state: *const RenderState) !void {
        if (!self.stale) return;

        try self.scratch.rebuild(alloc, state);
        if (!self.viewport.eql(&self.scratch)) {
            std.mem.swap(Viewport, &self.viewport, &self.scratch);
            for (self.matches) |*matches| matches.valid = false;
        }
        self.stale = false;
    }
};

/// A set of links. This provides a higher level API for renderers
/// to match against a viewport and determine if cells are part of
/// a link.
pub const Set = struct {
    links: []Link,

    /// Returns the slice of links from the configuration.
    pub fn fromConfig(
        alloc: Allocator,
        config: []const inputpkg.Link,
    ) !Set {
        var links: std.ArrayList(Link) = .empty;
        defer links.deinit(alloc);

        for (config) |link| {
            var regex = try link.oniRegex();
            errdefer regex.deinit();
            try links.append(alloc, .{
                .regex = regex,
                .highlight = link.highlight,
            });
        }

        return .{ .links = try links.toOwnedSlice(alloc) };
    }

    pub fn deinit(self: *Set, alloc: Allocator) void {
        for (self.links) |*link| link.deinit();
        alloc.free(self.links);
    }

    /// Adds cells matched by active regex links to the result.
    pub fn renderCellMap(
        self: *const Set,
        alloc: Allocator,
        cache: *Cache,
        result: *RenderState.CellSet,
        render_state: *const RenderState,
        mouse_viewport: ?point.Coordinate,
        mouse_mods: inputpkg.Mods,
    ) !void {
        // Don't build the viewport or allocate match storage unless an active
        // link needs it.
        for (self.links) |*link| {
            if (link.active(mouse_viewport, mouse_mods)) break;
        } else return;

        try cache.rebuild(alloc, render_state);
        if (cache.matches.len == 0) {
            cache.matches = try alloc.alloc(Cache.Matches, self.links.len);
            @memset(cache.matches, .{});
        }
        assert(cache.matches.len == self.links.len);

        const str = cache.viewport.text.items;
        const map = cache.viewport.map.items;
        for (self.links, cache.matches) |*link, *matches| {
            if (!link.active(mouse_viewport, mouse_mods)) continue;
            const hover: ?point.Coordinate = switch (link.highlight) {
                .always, .always_mods => null,
                .hover, .hover_mods => mouse_viewport.?,
            };

            if (matches.valid) {
                for (matches.ranges.items) |range| try range.add(alloc, result, map, hover);
                continue;
            }

            matches.ranges.clearRetainingCapacity();
            errdefer matches.ranges.clearRetainingCapacity();
            var offset: usize = 0;
            while (offset < str.len) {
                var region = link.regex.search(str[offset..], .{}) catch |err| switch (err) {
                    error.Mismatch => break,
                    else => return err,
                };
                defer region.deinit();

                const range: Cache.Range = .{
                    .start = offset + @as(usize, @intCast(region.starts()[0])),
                    .end = offset + @as(usize, @intCast(region.ends()[0])),
                };
                defer offset = range.end;
                if (range.start == range.end) continue;

                // Emit before the next search so a later error leaves the
                // same cells in the result as an uncached search.
                try range.add(alloc, result, map, hover);
                try matches.ranges.append(alloc, range);
            }
            matches.valid = true;
        }
    }
};

// Keep the uncached, per-byte hover lookup as the differential oracle.
fn renderCellMapReference(
    set: *const Set,
    alloc: Allocator,
    result: *RenderState.CellSet,
    render_state: *const RenderState,
    mouse_viewport: ?point.Coordinate,
    mouse_mods: inputpkg.Mods,
) !void {
    for (set.links) |*link| {
        if (link.active(mouse_viewport, mouse_mods)) break;
    } else return;

    var builder: std.Io.Writer.Allocating = .init(alloc);
    defer builder.deinit();
    var map: RenderState.StringMap = .empty;
    defer map.deinit(alloc);
    try render_state.string(&builder.writer, .{ .alloc = alloc, .map = &map });
    const str = builder.writer.buffered();

    for (set.links) |*link| {
        if (!link.active(mouse_viewport, mouse_mods)) continue;

        var offset: usize = 0;
        while (offset < str.len) {
            var region = link.regex.search(str[offset..], .{}) catch |err| switch (err) {
                error.Mismatch => break,
                else => return err,
            };
            defer region.deinit();

            const start = offset + @as(usize, @intCast(region.starts()[0]));
            const end = offset + @as(usize, @intCast(region.ends()[0]));
            defer offset = end;

            switch (link.highlight) {
                .always, .always_mods => {},
                .hover, .hover_mods => if (mouse_viewport) |vp| {
                    for (map.items[start..end]) |pt| {
                        if (pt.eql(vp)) break;
                    } else continue;
                } else continue,
            }

            for (map.items[start..end]) |pt| try result.put(alloc, pt, {});
        }
    }
}

test "renderCellMap" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var cache: Cache = .{};
    defer cache.deinit(alloc);
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &cache,
        &result,
        &state,
        null,
        .{},
    );
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}

test "renderCellMap hover links" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },
    });
    defer set.deinit(alloc);

    var cache: Cache = .{};
    defer cache.deinit(alloc);

    // Not hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &cache,
            &result,
            &state,
            null,
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }

    // Hovering over the first link
    {
        var result: terminal.RenderState.CellSet = .empty;
        defer result.deinit(alloc);
        try set.renderCellMap(
            alloc,
            &cache,
            &result,
            &state,
            .{ .x = 1, .y = 0 },
            .{},
        );

        // Test our matches
        try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
        try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
        try testing.expect(result.contains(.{ .x = 1, .y = 1 }));
        try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
    }
}

test "renderCellMap inactive links don't allocate" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    var t: terminal.Terminal = try .init(io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .hover = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },

        .{
            .regex = "IJ",
            .action = .{ .open = {} },
            .highlight = .{ .hover_mods = .{ .shift = true } },
        },
    });
    defer set.deinit(alloc);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    const failing_alloc = failing.allocator();

    var cache: Cache = .{};
    defer cache.deinit(failing_alloc);
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(failing_alloc);
    try set.renderCellMap(
        failing_alloc,
        &cache,
        &result,
        &state,
        null,
        .{},
    );

    try testing.expectEqual(@as(usize, 0), result.count());
}

fn expectCachedCellMap(
    set: *const Set,
    cache: *Cache,
    state: *const RenderState,
    mouse: ?point.Coordinate,
    mods: inputpkg.Mods,
) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    var actual: RenderState.CellSet = .empty;
    defer actual.deinit(alloc);
    var expected: RenderState.CellSet = .empty;
    defer expected.deinit(alloc);
    try set.renderCellMap(alloc, cache, &actual, state, mouse, mods);
    try renderCellMapReference(set, alloc, &expected, state, mouse, mods);
    try testing.expectEqual(expected.count(), actual.count());
    for (expected.keys(), actual.keys()) |a, b| try testing.expectEqual(a, b);
}

test "renderCellMap distinguishes a newline from the end of a wrapped row" {
    const testing = std.testing;
    const alloc = testing.allocator;
    try oni.testing.ensureInit();

    var t: terminal.Terminal = try .init(testing.io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("ABe\u{301}字CD");

    var state: RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    var set = try Set.fromConfig(alloc, &.{.{
        .regex = "Be\u{301}字\\x00CD\\x00{3}\\n",
        .action = .{ .open = {} },
        .highlight = .{ .hover = {} },
    }});
    defer set.deinit(alloc);
    var cache: Cache = .{};
    defer cache.deinit(alloc);
    var result: RenderState.CellSet = .empty;
    defer result.deinit(alloc);

    try set.renderCellMap(alloc, &cache, &result, &state, .{ .x = 5, .y = 0 }, .{});
    try testing.expectEqual(@as(usize, 0), result.count());

    try set.renderCellMap(alloc, &cache, &result, &state, .{ .x = 5, .y = 1 }, .{});
    try testing.expectEqual(@as(usize, 10), result.count());
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 5, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 5, .y = 0 }));
}

test "renderCellMap retains viewport changes while links are inactive" {
    const testing = std.testing;
    const alloc = testing.allocator;
    try oni.testing.ensureInit();

    var t: terminal.Terminal = try .init(testing.io, alloc, .{ .cols = 5, .rows = 3 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    var set = try Set.fromConfig(alloc, &.{.{
        .regex = "AB",
        .action = .{ .open = {} },
        .highlight = .{ .hover_mods = .{ .ctrl = true } },
    }});
    defer set.deinit(alloc);
    var cache: Cache = .{};
    defer cache.deinit(alloc);

    const mouse: point.Coordinate = .{};
    const ctrl: inputpkg.Mods = .{ .ctrl = true };
    stream.nextSlice("AB");
    try state.update(alloc, &t);
    cache.observe(&state);
    try expectCachedCellMap(&set, &cache, &state, mouse, ctrl);
    state.dirty = .false;

    stream.nextSlice("\rCD");
    try state.update(alloc, &t);
    cache.observe(&state);
    try expectCachedCellMap(&set, &cache, &state, mouse, .{});
    state.dirty = .false;

    try state.update(alloc, &t);
    cache.observe(&state);
    try expectCachedCellMap(&set, &cache, &state, mouse, ctrl);
}

test "renderCellMap matches the uncached lookup across viewport updates" {
    const testing = std.testing;
    const alloc = testing.allocator;
    try oni.testing.ensureInit();

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 9,
        .rows = 5,
        .max_scrollback_bytes = null,
    });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    var state: RenderState = .empty;
    defer state.deinit(alloc);
    state.reuse_rows = true;

    const configs: []const []const inputpkg.Link = &.{
        &.{
            .{ .regex = "AB", .highlight = .{ .hover_mods = .{ .ctrl = true } }, .action = .{ .open = {} } },
            .{ .regex = "字", .highlight = .{ .always_mods = .{ .shift = true } }, .action = .{ .open = {} } },
            // The empty end-of-string match advances to the end of the
            // viewport, so the uncached loop terminates too.
            .{ .regex = "(?:CD|\\z)", .highlight = .{ .hover_mods = .{ .alt = true } }, .action = .{ .open = {} } },
        },
        &.{
            .{ .regex = "(?:.|\\n)+", .highlight = .{ .hover = {} }, .action = .{ .open = {} } },
            .{ .regex = "e\u{301}", .highlight = .{ .always = {} }, .action = .{ .open = {} } },
            .{ .regex = "CD|\\n", .highlight = .{ .always_mods = .{ .ctrl = true } }, .action = .{ .open = {} } },
        },
        &.{
            .{ .regex = "AB.", .highlight = .{ .hover = {} }, .action = .{ .open = {} } },
            .{ .regex = "BCD|字", .highlight = .{ .hover = {} }, .action = .{ .open = {} } },
        },
        &.{},
    };
    var config: usize = 0;
    var set = try Set.fromConfig(alloc, configs[config]);
    defer set.deinit(alloc);
    var cache: Cache = .{};
    defer cache.deinit(alloc);

    const first_page = t.screens.active.pages.pages.first.?;
    for (0..3 * @as(usize, first_page.capacity().rows)) |i| {
        stream.nextSlice(if (i % 2 == 0) "ABCD0123456789\r\n" else "字 CD\r\n");
    }
    if (t.compress(.full) == .complete) try testing.expect(first_page.summary() != null);
    t.scrollViewport(.{ .row = first_page.rows() - 2 });

    var prng = std.Random.DefaultPrng.init(0x4c49_4e4b);
    const rand = prng.random();
    const edits: []const []const u8 = &.{
        "ABCD0123456789",
        "\r\n",
        "字 e\u{301}",
        "\r\x1b[KAB",
        "\r\n\x1b]133;A\x1b\\CD",
        "\x1b[1;2HABCD",
        "\x1b[31mAB\x1b[0m",
        "        ",
    };
    const mods: []const inputpkg.Mods = &.{ .{}, .{ .ctrl = true }, .{ .shift = true }, .{ .alt = true } };

    for (0..3000) |step| {
        if (step != 0) {
            switch (rand.uintLessThan(u8, 16)) {
                0...4 => stream.nextSlice(edits[rand.uintLessThan(usize, edits.len)]),
                5 => t.scrollViewport(.{ .delta = rand.intRangeAtMost(isize, -8, 8) }),
                6 => t.scrollViewport(if (rand.boolean()) .top else .bottom),
                7 => try t.resize(alloc, .{
                    .cols = rand.intRangeAtMost(u16, 3, 12),
                    .rows = rand.intRangeAtMost(u16, 2, 8),
                }),
                8 => {
                    config = rand.uintLessThan(usize, configs.len);
                    var replacement = try Set.fromConfig(alloc, configs[config]);
                    std.mem.swap(Set, &set, &replacement);
                    replacement.deinit(alloc);
                    cache.clearMatches(alloc);
                },
                9 => stream.nextSlice("\x1b[?5h\x1b[?5l"),
                10 => {
                    state.deinit(alloc);
                    state = .empty;
                    state.reuse_rows = true;
                    cache.invalidate();
                },
                else => {},
            }
        }

        try state.update(alloc, &t);
        cache.observe(&state);
        const mouse: ?point.Coordinate = if (rand.uintLessThan(u8, 4) == 0)
            null
        else
            .{
                // Include the newline column and an out-of-viewport column.
                .x = rand.intRangeAtMost(u16, 0, state.cols + 1),
                .y = rand.intRangeAtMost(u32, 0, state.rows - 1),
            };
        try expectCachedCellMap(&set, &cache, &state, mouse, mods[rand.uintLessThan(usize, mods.len)]);
        state.dirty = .false;
    }
}

test "renderCellMap mods no match" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 5,
        .rows = 3,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    const str = "1ABCD2EFGH\r\n3IJKL";
    s.nextSlice(str);

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);
    try state.update(alloc, &t);

    // Get a set
    var set = try Set.fromConfig(alloc, &.{
        .{
            .regex = "AB",
            .action = .{ .open = {} },
            .highlight = .{ .always = {} },
        },

        .{
            .regex = "EF",
            .action = .{ .open = {} },
            .highlight = .{ .always_mods = .{ .ctrl = true } },
        },
    });
    defer set.deinit(alloc);

    // Get our matches
    var cache: Cache = .{};
    defer cache.deinit(alloc);
    var result: terminal.RenderState.CellSet = .empty;
    defer result.deinit(alloc);
    try set.renderCellMap(
        alloc,
        &cache,
        &result,
        &state,
        null,
        .{},
    );

    // Test our matches
    try testing.expect(!result.contains(.{ .x = 0, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 1, .y = 0 }));
    try testing.expect(result.contains(.{ .x = 2, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 3, .y = 0 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 1 }));
    try testing.expect(!result.contains(.{ .x = 1, .y = 2 }));
}
