const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const fastmem = @import("../fastmem.zig");
const font = @import("../font/main.zig");
const terminal = @import("../terminal/main.zig");
const renderer = @import("../renderer.zig");
const shaderpkg = renderer.Renderer.API.shaders;
const symbols = @import("../unicode/symbols_table.zig").table;
const Damage = @import("Dmabuf.zig").Damage;
const damage_enabled = @hasDecl(renderer.Renderer.API, "setViewport");

const CellTextRow = std.ArrayList(shaderpkg.CellText);

/// The text shader places glyphs relative to the bottom of their grid row.
const Ink = union(enum) {
    none,
    unbounded,
    bounds: struct { y: u16, top: i32, bottom: i32 },

    fn fromRow(items: []const shaderpkg.CellText) Ink {
        var ink: Ink = .none;
        for (items) |*glyph| {
            const height = glyph.glyph_size[1];
            if (height == 0 or glyph.glyph_size[0] == 0) continue;
            if (height > DamageLayout.max_coordinate) return .unbounded;
            const y = glyph.grid_pos[1];
            const top = -@as(i32, glyph.bearings[1]);
            const bottom = top + @as(i32, @intCast(height));
            switch (ink) {
                .none => ink = .{ .bounds = .{ .y = y, .top = top, .bottom = bottom } },
                .unbounded => unreachable,
                .bounds => |*bounds| {
                    if (y != bounds.y) return .unbounded;
                    bounds.top = @min(bounds.top, top);
                    bounds.bottom = @max(bounds.bottom, bottom);
                },
            }
        }
        return ink;
    }
};

/// Pixel geometry for the stock OpenGL text and background shaders.
pub const DamageLayout = struct {
    height: u32,
    rows: u16,
    cell_height: u32,
    padding_top: u32,
    padding_bottom: u32,
    extend_top: bool = false,
    extend_bottom: bool = false,

    // Bound the float projection and rasterization error well below a pixel.
    // The actual bounds are rounded outward by a pixel on either side.
    const max_coordinate = std.math.maxInt(u16);

    fn supported(self: DamageLayout) bool {
        return self.height <= max_coordinate and self.rows > 0 and self.cell_height > 0 and
            @as(u64, self.padding_top) + self.padding_bottom <= self.height and
            @as(u64, self.rows) * self.cell_height + self.padding_top <= max_coordinate;
    }

    fn cellBottom(self: DamageLayout, y: u16) i32 {
        return @intCast((@as(u32, y) + 1) * self.cell_height + self.padding_top);
    }

    fn band(self: DamageLayout, top: i32, bottom: i32) Damage {
        const height: i32 = @intCast(self.height);
        const lo: u32 = @intCast(std.math.clamp(top - 1, 0, height));
        const hi: u32 = @intCast(std.math.clamp(bottom + 1, 0, height));
        if (lo >= hi) return .none;
        if (lo == 0 and hi == self.height) return .full;
        return .{ .band = .{ .start = lo, .end = hi } };
    }

    fn row(self: DamageLayout, y: u16) Damage {
        const bottom = self.cellBottom(y);
        return self.band(
            if (y == 0 and self.extend_top) 0 else bottom - @as(i32, @intCast(self.cell_height)),
            if (y == self.rows - 1 and self.extend_bottom) @intCast(self.height) else bottom,
        );
    }

    fn ink(self: DamageLayout, value: Ink) Damage {
        return switch (value) {
            .none => .none,
            .unbounded => .full,
            .bounds => |bounds| if (bounds.y >= self.rows) .full else b: {
                const bottom = self.cellBottom(bounds.y);
                break :b self.band(bottom + bounds.top, bottom + bounds.bottom);
            },
        };
    }
};

/// The possible cell content keys that exist.
pub const Key = enum {
    bg,
    text,
    underline,
    strikethrough,
    overline,

    /// Returns the GPU vertex type for this key.
    pub fn CellType(self: Key) type {
        return switch (self) {
            .bg => shaderpkg.CellBg,

            .text,
            .underline,
            .strikethrough,
            .overline,
            => shaderpkg.CellText,
        };
    }
};

/// The contents of all the cells in the terminal.
///
/// The goal of this data structure is to allow for efficient row-wise
/// clearing of data from the GPU buffers, to allow for row-wise dirty
/// tracking to eliminate the overhead of rebuilding the GPU buffers
/// each frame.
///
/// Must be initialized by resizing before calling any operations.
pub const Contents = struct {
    size: renderer.GridSize = .{ .rows = 0, .columns = 0 },

    /// Flat array containing cell background colors for the terminal grid.
    ///
    /// Indexed as `bg_cells[row * size.columns + col]`.
    ///
    /// Prefer accessing with `Contents.bgCell(row, col).*` instead
    /// of directly indexing in order to avoid integer size bugs.
    bg_cells: []shaderpkg.CellBg = &.{},

    /// The lists which hold all of the foreground cells. When sized with
    /// Contents.resize the individual ArrayLists are given enough room that
    /// they can hold a single row with #cols glyphs, underlines, and
    /// strikethroughs; however, appendAssumeCapacity MUST NOT be used since
    /// it is possible to exceed this with combining glyphs that add a glyph
    /// but take up no column since they combine with the previous one, as
    /// well as with fonts that perform multi-substitutions for glyphs, which
    /// can result in a similar situation where multiple glyphs reside in the
    /// same column.
    ///
    /// Allocations should nevertheless be exceedingly rare since hitting the
    /// initial capacity of a list would require a row filled with underlined
    /// struck through characters, at least one of which is a multi-glyph
    /// composite.
    ///
    /// Rows are indexed as Contents.fg_rows[y + 1], because the first list in
    /// the collection is reserved for the cursor, which must be the first item
    /// in the buffer.
    ///
    /// Must be initialized by calling resize on the Contents struct before
    /// calling any operations.
    fg_rows: []CellTextRow = &.{},

    revision: u64 = 1,
    full_revision: u64 = 1,
    row_revisions: []RowRevision = &.{},
    drawn_revision: if (damage_enabled) u64 else void = if (damage_enabled) 0 else {},

    const PreviousInk = struct {
        revision: u64 = 0,
        ink: Ink = .none,
    };

    const RowRevision = struct {
        content: u64 = 0,
        length: u64 = 0,
        previous: if (damage_enabled) PreviousInk else void =
            if (damage_enabled) .{} else {},
    };

    const Range = struct {
        start: usize = 0,
        end: usize = 0,
    };

    pub const Upload = struct {
        bg: Range = .{},
        fg: Range = .{},
        fg_offset: usize = 0,
        fg_count: usize = 0,
    };

    /// Lists retain their packed order. A length change invalidates the
    /// offsets of all following lists, even if their contents are unchanged.
    pub fn uploadSince(self: *const Contents, revision: u64) ?Upload {
        if (revision == self.revision) return null;

        var result: Upload = .{};
        const full = revision < self.full_revision;
        if (full) {
            result.bg.end = self.bg_cells.len;
            result.fg.end = self.fg_rows.len;
            for (self.fg_rows) |row| result.fg_count += row.items.len;
            return result;
        }

        const columns: usize = self.size.columns;
        var shifted = false;
        for (self.fg_rows, self.row_revisions, 0..) |row, rev, i| {
            const dirty = rev.content > revision;
            // Neither cursor list has an associated background row.
            if (dirty and i != 0 and i + 1 < self.fg_rows.len) {
                const bg_start = (i - 1) * columns;
                if (result.bg.end == 0) result.bg.start = bg_start;
                result.bg.end = bg_start + columns;
            }

            shifted = shifted or rev.length > revision;
            if ((dirty or shifted) and row.items.len != 0) {
                if (result.fg.end == 0) {
                    result.fg.start = i;
                    result.fg_offset = result.fg_count;
                }
                result.fg.end = i + 1;
            }
            result.fg_count += row.items.len;
        }

        return result;
    }

    /// Record the ink before the first mutation since the retained draw.
    /// Subsequent rebuilds before the next draw cannot replace this bound.
    fn preserveInk(self: *Contents, i: usize) void {
        if (comptime !damage_enabled) return;
        if (self.drawn_revision < self.full_revision) return;
        const previous = &self.row_revisions[i].previous;
        if (previous.revision == self.drawn_revision) return;
        previous.* = .{
            .revision = self.drawn_revision,
            .ink = .fromRow(self.fg_rows[i].items),
        };
    }

    /// Compute the damage independently of any GPU slot's upload revision.
    /// The cursor shader can recolor a row even without a cursor glyph.
    pub fn damageSince(
        self: *const Contents,
        layout: DamageLayout,
        cursor_rows: [2]?u16,
    ) Damage {
        if (!layout.supported() or layout.rows != self.size.rows or
            self.drawn_revision < self.full_revision) return .full;
        if (self.drawn_revision == self.revision and
            cursor_rows[0] == null and cursor_rows[1] == null) return .none;

        var damage: Damage = .none;
        const last = self.fg_rows.len - 1;
        for (self.row_revisions, self.fg_rows, 0..) |rev, *row, i| {
            const dirty = rev.content > self.drawn_revision;
            const y: ?u16 = if (i == 0 or i == last) null else @intCast(i - 1);
            const recolored = y != null and (y == cursor_rows[0] or y == cursor_rows[1]);
            if (!dirty and !recolored) {
                if (y != null or row.items.len == 0) continue;
                // A cursor list holds one glyph. Its shader still reads the
                // background at its grid position, even past the row edge.
                const cursor_y = row.items[0].grid_pos[1];
                if (cursor_y >= self.size.rows) return .full;
                if (self.row_revisions[@as(usize, cursor_y) + 1].content <= self.drawn_revision) continue;
            }
            if (y) |row_y| damage = damage.merged(layout.row(row_y));
            if (dirty) {
                if (rev.previous.revision != self.drawn_revision) return .full;
                damage = damage.merged(layout.ink(rev.previous.ink));
            }
            damage = damage.merged(layout.ink(.fromRow(row.items)));
            if (damage == .full) break;
        }
        // Two clipped or extended bands can cover the entire surface.
        if (damage == .band and damage.band.height() == layout.height) return .full;
        return damage;
    }

    /// Record the final length of a rebuilt row, including any preedit cells.
    pub fn rowRebuilt(self: *Contents, y: terminal.size.CellCountInt, old_len: usize) void {
        const i = @as(usize, y) + 1;
        self.markRow(i, old_len != self.fg_rows[i].items.len);
    }

    fn markRow(self: *Contents, i: usize, length_changed: bool) void {
        self.revision += 1;
        const rev = &self.row_revisions[i];
        rev.content = self.revision;
        if (length_changed) rev.length = self.revision;
    }

    pub fn deinit(self: *Contents, alloc: Allocator) void {
        alloc.free(self.bg_cells);
        for (self.fg_rows) |*row| row.deinit(alloc);
        alloc.free(self.fg_rows);
        alloc.free(self.row_revisions);
    }

    /// Resize the cell contents for the given grid size. This will
    /// always invalidate the entire cell contents.
    pub fn resize(
        self: *Contents,
        alloc: Allocator,
        size: renderer.GridSize,
    ) Allocator.Error!void {
        const row_count: usize = size.rows;

        // The two extra lists hold cursor cells: index 0 is drawn before the
        // row contents, and index row_count + 1 is drawn after them.
        const fg_rows = try alloc.alloc(CellTextRow, row_count + 2);
        @memset(fg_rows, .empty);
        errdefer {
            for (fg_rows) |*row| row.deinit(alloc);
            alloc.free(fg_rows);
        }

        // Foreground rows hold glyphs plus underlines, overlines, and
        // strikethroughs. Three entries per column cover the common cases
        // without reserving space for every decoration combination. We can't
        // assume this capacity because combining glyphs and font substitutions
        // can produce arbitrarily many glyphs in one column.
        const fg_row_capacity = @as(usize, size.columns) * 3;

        // The cursor lists need just one cell. The rest get the full capacity.
        fg_rows[0] = try .initCapacity(alloc, 1);
        fg_rows[row_count + 1] = try .initCapacity(alloc, 1);
        for (fg_rows[1 .. row_count + 1]) |*row| {
            row.* = try .initCapacity(alloc, fg_row_capacity);
        }

        const row_revisions = try alloc.alloc(RowRevision, fg_rows.len);
        errdefer alloc.free(row_revisions);
        @memset(row_revisions, .{});

        const bg_cells = try alloc.realloc(
            self.bg_cells,
            row_count * @as(usize, size.columns),
        );

        // Perform the swap, no going back from here.
        errdefer comptime unreachable;
        for (self.fg_rows) |*row| row.deinit(alloc);
        alloc.free(self.fg_rows);
        alloc.free(self.row_revisions);
        self.size = size;
        self.bg_cells = bg_cells;
        self.fg_rows = fg_rows;
        self.row_revisions = row_revisions;
        self.reset();
    }

    /// Reset the cell contents to an empty state without resizing.
    pub fn reset(self: *Contents) void {
        @memset(self.bg_cells, .{ 0, 0, 0, 0 });
        for (self.fg_rows) |*row| row.clearRetainingCapacity();
        self.revision += 1;
        self.full_revision = self.revision;
    }

    /// Move retained rows by a nonzero signed y offset. The caller must
    /// clear and rebuild the exposed rows. The cursor has its own lists
    /// and does not move with the row contents.
    pub fn shiftRows(self: *Contents, shift: isize) void {
        const rows: usize = self.size.rows;
        const columns: usize = self.size.columns;
        const amount = @abs(shift);
        assert(amount > 0 and amount < rows);

        const fg = self.fg_rows[1..][0..rows];
        const retained = rows - amount;
        const src = if (shift < 0) amount else 0;
        const dst = if (shift > 0) amount else 0;
        fastmem.rotate(CellTextRow, fg, if (shift < 0) amount else retained);
        for (fg[dst..][0..retained], dst..) |row, y| {
            for (row.items) |*instance| instance.grid_pos[1] = @intCast(y);
        }

        fastmem.move(
            shaderpkg.CellBg,
            self.bg_cells[dst * columns ..][0 .. retained * columns],
            self.bg_cells[src * columns ..][0 .. retained * columns],
        );

        // Both the background rows and packed foreground offsets moved.
        self.revision += 1;
        self.full_revision = self.revision;
    }

    /// Set the cursor value. If the value is null then the cursor is hidden.
    pub fn setCursor(
        self: *Contents,
        v: ?shaderpkg.CellText,
        cursor_style: ?renderer.CursorStyle,
    ) void {
        if (self.size.rows == 0) return;
        const last = self.fg_rows.len - 1;
        const style = cursor_style orelse {
            self.setCursorAt(0, null);
            self.setCursorAt(last, null);
            return;
        };

        // Block cursors precede text, other cursors follow it.
        self.setCursorAt(0, if (style == .block) v else null);
        self.setCursorAt(last, if (style != .block) v else null);
    }

    fn setCursorAt(self: *Contents, i: usize, value: ?shaderpkg.CellText) void {
        const row = &self.fg_rows[i];
        const had_cursor = row.items.len != 0;
        if (value) |cell| {
            if (had_cursor and std.meta.eql(row.items[0], cell)) return;
            self.preserveInk(i);
            row.clearRetainingCapacity();
            row.appendAssumeCapacity(cell);
        } else {
            if (!had_cursor) return;
            self.preserveInk(i);
            row.clearRetainingCapacity();
        }

        self.markRow(i, had_cursor != (value != null));
    }

    /// Returns the current cursor glyph if present, checking both cursor lists.
    pub fn getCursorGlyph(self: *Contents) ?shaderpkg.CellText {
        if (self.size.rows == 0) return null;
        if (self.fg_rows[0].items.len > 0) {
            return self.fg_rows[0].items[0];
        }
        if (self.fg_rows[self.size.rows + 1].items.len > 0) {
            return self.fg_rows[self.size.rows + 1].items[0];
        }
        return null;
    }

    /// Access a background cell. Prefer this function over direct indexing
    /// of `bg_cells` in order to avoid integer size bugs causing overflows.
    pub inline fn bgCell(
        self: *Contents,
        row: usize,
        col: usize,
    ) *shaderpkg.CellBg {
        return &self.bg_cells[row * self.size.columns + col];
    }

    /// Add a cell to the appropriate list. Adding the same cell twice will
    /// result in duplication in the vertex buffer. The caller should clear
    /// the corresponding row with Contents.clear to remove old cells first.
    pub fn add(
        self: *Contents,
        alloc: Allocator,
        comptime key: Key,
        cell: key.CellType(),
    ) Allocator.Error!void {
        const y = cell.grid_pos[1];

        assert(y < self.size.rows);

        switch (key) {
            .bg => comptime unreachable,

            .text,
            .underline,
            .strikethrough,
            .overline,
            // We have a special list containing the cursor cell at the start
            // of our fg row collection, so we need to add 1 to the y to get
            // the correct index.
            => try self.fg_rows[y + 1].append(alloc, cell),
        }
    }

    /// Clear all of the cell contents for a given row.
    pub fn clear(self: *Contents, y: terminal.size.CellCountInt) void {
        assert(y < self.size.rows);

        @memset(self.bg_cells[@as(usize, y) * self.size.columns ..][0..self.size.columns], .{ 0, 0, 0, 0 });

        // We have a special list containing the cursor cell at the start
        // of our fg row collection, so we need to add 1 to the y to get
        // the correct index.
        const i = @as(usize, y) + 1;
        self.preserveInk(i);
        self.fg_rows[i].clearRetainingCapacity();
    }
};

test "OpenGL row damage clips edge padding and covers neighboring glyph pixels" {
    const layout: DamageLayout = .{
        .height = 100,
        .rows = 4,
        .cell_height = 20,
        .padding_top = 4,
        .padding_bottom = 6,
        .extend_top = true,
        .extend_bottom = true,
    };
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Damage{ .band = .{ .start = 0, .end = 25 } }, layout.row(0));
    try expectEqual(Damage{ .band = .{ .start = 23, .end = 45 } }, layout.row(1));
    try expectEqual(Damage{ .band = .{ .start = 63, .end = 100 } }, layout.row(3));
    try expectEqual(Damage{ .band = .{ .start = 11, .end = 64 } }, layout.ink(.{ .bounds = .{
        .y = 1,
        .top = -32,
        .bottom = 19,
    } }));
}

test "OpenGL row damage retains the largest old glyph across repeated rebuilds" {
    if (comptime !damage_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const expectEqual = std.testing.expectEqual;
    var c: Contents = .{};
    defer c.deinit(alloc);
    try c.resize(alloc, .{ .rows = 5, .columns = 4 });

    const layout: DamageLayout = .{ .height = 100, .rows = 5, .cell_height = 20, .padding_top = 0, .padding_bottom = 0 };
    try expectEqual(Damage.full, c.damageSince(layout, .{ null, null }));

    var glyph: shaderpkg.CellText = .{ .atlas = .grayscale, .grid_pos = .{ 1, 2 }, .color = @splat(255) };
    glyph.glyph_size = .{ 4, 49 };
    glyph.bearings[1] = 37;
    try c.add(alloc, .text, glyph);
    c.rowRebuilt(2, 0);
    c.drawn_revision = c.revision;

    c.clear(2);
    glyph.glyph_size[1] = 12;
    glyph.bearings[1] = 15;
    try c.add(alloc, .text, glyph);
    c.rowRebuilt(2, 1);
    c.clear(2);
    c.rowRebuilt(2, 1);
    try expectEqual(Damage{ .band = .{ .start = 22, .end = 73 } }, c.damageSince(layout, .{ null, null }));

    glyph.glyph_size[1] = DamageLayout.max_coordinate + @as(u32, 1);
    try c.add(alloc, .text, glyph);
    c.rowRebuilt(2, 0);
    try expectEqual(Damage.full, c.damageSince(layout, .{ null, null }));
}

test "OpenGL row damage separates background-only changes from scrolling" {
    if (comptime !damage_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const expectEqual = std.testing.expectEqual;
    var c: Contents = .{};
    defer c.deinit(alloc);
    try c.resize(alloc, .{ .rows = 5, .columns = 4 });

    const layout: DamageLayout = .{ .height = 100, .rows = 5, .cell_height = 20, .padding_top = 0, .padding_bottom = 0 };
    c.drawn_revision = c.revision;
    c.clear(2);
    c.bgCell(2, 0).* = .{ 25, 25, 25, 255 };
    c.rowRebuilt(2, 0);
    try expectEqual(Damage{ .band = .{ .start = 39, .end = 61 } }, c.damageSince(layout, .{ null, null }));

    c.drawn_revision = c.revision;
    c.shiftRows(-1);
    try expectEqual(Damage.full, c.damageSince(layout, .{ null, null }));
}

test "OpenGL cursor damage includes erased glyphs and recolored rows" {
    if (comptime !damage_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const expectEqual = std.testing.expectEqual;
    var c: Contents = .{};
    defer c.deinit(alloc);
    try c.resize(alloc, .{ .rows = 5, .columns = 4 });

    const layout: DamageLayout = .{ .height = 100, .rows = 5, .cell_height = 20, .padding_top = 0, .padding_bottom = 0 };
    var glyph: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 1, 1 },
        .color = @splat(255),
        .glyph_size = .{ 4, 20 },
        .bearings = .{ 0, 29 },
    };
    c.setCursor(glyph, .block);
    c.drawn_revision = c.revision;

    glyph.grid_pos[1] = 3;
    glyph.bearings[1] = 16;
    c.setCursor(glyph, .bar);
    try expectEqual(Damage{ .band = .{ .start = 10, .end = 85 } }, c.damageSince(layout, .{ 1, null }));

    c.drawn_revision = c.revision;
    c.setCursor(null, null);
    try expectEqual(Damage{ .band = .{ .start = 63, .end = 85 } }, c.damageSince(layout, .{ null, null }));

    c.drawn_revision = c.revision;
    try expectEqual(Damage{ .band = .{ .start = 19, .end = 81 } }, c.damageSince(layout, .{ 1, 3 }));
}

test "OpenGL cursor damage includes unchanged overhanging cursor on a changed background" {
    if (comptime !damage_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const expectEqual = std.testing.expectEqual;
    const layout: DamageLayout = .{ .height = 100, .rows = 5, .cell_height = 20, .padding_top = 0, .padding_bottom = 0 };
    const glyph: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 1, 2 },
        .color = @splat(255),
        .glyph_size = .{ 4, 36 },
        .bearings = .{ 0, 27 },
        .bools = .{ .is_cursor_glyph = true },
    };

    for ([_]renderer.CursorStyle{ .block, .bar }) |style| {
        var c: Contents = .{};
        defer c.deinit(alloc);
        try c.resize(alloc, .{ .rows = 5, .columns = 4 });
        c.setCursor(glyph, style);
        c.drawn_revision = c.revision;

        c.clear(1);
        c.bgCell(1, 1).* = .{ 25, 25, 25, 255 };
        c.rowRebuilt(1, 0);
        try expectEqual(Damage{ .band = .{ .start = 19, .end = 41 } }, c.damageSince(layout, .{ null, null }));
        c.drawn_revision = c.revision;

        c.clear(2);
        c.bgCell(2, 1).* = .{ 25, 25, 25, 255 };
        c.rowRebuilt(2, 0);
        c.setCursor(glyph, style);
        try expectEqual(Damage{ .band = .{ .start = 32, .end = 70 } }, c.damageSince(layout, .{ null, null }));
    }
}

test "shifted GPU rows match a full rewrite in either direction" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const grid: renderer.GridSize = .{ .rows = 5, .columns = 3 };
    const Scene = struct {
        fn row(out: *Contents, y: usize, id: u8) void {
            const old_len = out.fg_rows[y + 1].items.len;
            out.clear(@intCast(y));
            for (0..out.size.columns) |x| out.bgCell(y, x).* = .{ id, @intCast(x), 0, 255 };
            for (0..id % 4) |x| {
                var item = std.mem.zeroes(shaderpkg.CellText);
                item.grid_pos = .{ @intCast(x), @intCast(y) };
                item.color = .{ id, 1, 2, 255 };
                item.glyph_pos = .{ id, @intCast(x) };
                out.fg_rows[y + 1].appendAssumeCapacity(item);
            }
            out.rowRebuilt(@intCast(y), old_len);
        }
    };

    const before = [_]u8{ 1, 2, 3, 4, 5 };
    for ([_]isize{ -1, 2 }) |shift| {
        var moved: Contents = .{};
        defer moved.deinit(alloc);
        try moved.resize(alloc, grid);
        var fresh: Contents = .{};
        defer fresh.deinit(alloc);
        try fresh.resize(alloc, grid);

        var cursor = std.mem.zeroes(shaderpkg.CellText);
        cursor.grid_pos = .{ 2, 2 };
        const cursor_style: renderer.CursorStyle = if (shift < 0) .bar else .block;
        moved.setCursor(cursor, cursor_style);
        fresh.setCursor(cursor, cursor_style);
        for (before, 0..) |id, y| Scene.row(&moved, y, id);
        const slot = moved.revision;
        moved.shiftRows(shift);

        var after = if (shift < 0) [_]u8{ 2, 3, 4, 5, 6 } else [_]u8{ 6, 7, 1, 2, 3 };
        after[2] = 9; // A retained row can be edited in the same update.
        for (after, 0..) |id, y| {
            if (id >= 6) Scene.row(&moved, y, id);
            Scene.row(&fresh, y, id);
        }

        try testing.expectEqualSlices(shaderpkg.CellBg, fresh.bg_cells, moved.bg_cells);
        var total: usize = 0;
        for (fresh.fg_rows, moved.fg_rows) |expected, actual| {
            try testing.expectEqualSlices(shaderpkg.CellText, expected.items, actual.items);
            total += expected.items.len;
        }
        try testing.expectEqual(Contents.Upload{
            .bg = .{ .end = fresh.bg_cells.len },
            .fg = .{ .end = fresh.fg_rows.len },
            .fg_count = total,
        }, moved.uploadSince(slot).?);
    }
}

test "cell uploads are relative to each slot revision" {
    const testing = std.testing;
    var cells: Contents = .{};
    defer cells.deinit(testing.allocator);
    try cells.resize(testing.allocator, .{ .rows = 4, .columns = 2 });

    const glyph: shaderpkg.CellText = std.mem.zeroes(shaderpkg.CellText);
    for (cells.fg_rows[1..5]) |*row| row.appendAssumeCapacity(glyph);
    var slots: [3]u64 = @splat(cells.revision);
    try testing.expectEqual(null, cells.uploadSince(slots[0]));

    cells.rowRebuilt(1, 1);
    try testing.expectEqual(Contents.Upload{
        .bg = .{ .start = 2, .end = 4 },
        .fg = .{ .start = 2, .end = 3 },
        .fg_offset = 1,
        .fg_count = 4,
    }, cells.uploadSince(slots[0]).?);
    slots[0] = cells.revision;

    cells.fg_rows[3].clearRetainingCapacity();
    cells.rowRebuilt(2, 1);
    try testing.expectEqual(Contents.Upload{
        .bg = .{ .start = 4, .end = 6 },
        .fg = .{ .start = 4, .end = 5 },
        .fg_offset = 2,
        .fg_count = 3,
    }, cells.uploadSince(slots[0]).?);
    try testing.expectEqual(Contents.Upload{
        .bg = .{ .start = 2, .end = 6 },
        .fg = .{ .start = 2, .end = 5 },
        .fg_offset = 1,
        .fg_count = 3,
    }, cells.uploadSince(slots[1]).?);
    slots[1] = cells.revision;

    cells.setCursor(glyph, .bar);
    try testing.expectEqual(Contents.Upload{
        .fg = .{ .start = 5, .end = 6 },
        .fg_offset = 3,
        .fg_count = 4,
    }, cells.uploadSince(slots[1]).?);
    try testing.expectEqual(Contents.Upload{
        .bg = .{ .start = 2, .end = 6 },
        .fg = .{ .start = 2, .end = 6 },
        .fg_offset = 1,
        .fg_count = 4,
    }, cells.uploadSince(slots[2]).?);
    slots[2] = cells.revision;

    cells.setCursor(glyph, .bar);
    try testing.expectEqual(null, cells.uploadSince(slots[2]));

    cells.setCursor(null, null);
    try testing.expectEqual(Contents.Upload{ .fg_count = 3 }, cells.uploadSince(slots[2]).?);
}

test "partial cell uploads match a full flatten across three slots" {
    const testing = std.testing;
    const rows = 5;
    var cells: Contents = .{};
    defer cells.deinit(testing.allocator);
    try cells.resize(testing.allocator, .{ .rows = rows, .columns = 2 });

    const Slot = struct {
        revision: u64 = 0,
        data: [rows * 3 + 2]u16 = undefined,
        len: usize = 0,
    };
    var slots: [3]Slot = @splat(.{});
    var prng = std.Random.DefaultPrng.init(0x78ab9c20);
    const random = prng.random();

    for (1..201) |step| {
        var glyph: shaderpkg.CellText = std.mem.zeroes(shaderpkg.CellText);
        glyph.grid_pos[0] = @intCast(step);

        switch (random.uintLessThan(u8, 8)) {
            0 => cells.reset(),
            1 => cells.setCursor(null, null),
            2 => cells.setCursor(glyph, .block),
            3 => cells.setCursor(glyph, .bar),
            else => {
                const y = random.uintLessThan(terminal.size.CellCountInt, rows);
                const row = &cells.fg_rows[@as(usize, y) + 1];
                const old_len = row.items.len;
                cells.clear(y);
                const len = random.uintLessThan(usize, 4);
                for (0..len) |_| row.appendAssumeCapacity(glyph);
                cells.rowRebuilt(y, old_len);
            },
        }

        const slot = &slots[random.uintLessThan(usize, slots.len)];
        if (cells.uploadSince(slot.revision)) |upload| {
            var offset = upload.fg_offset;
            for (cells.fg_rows[upload.fg.start..upload.fg.end]) |row| {
                for (row.items) |item| {
                    slot.data[offset] = item.grid_pos[0];
                    offset += 1;
                }
            }
            slot.len = upload.fg_count;
            slot.revision = cells.revision;
        }

        var expected: [rows * 3 + 2]u16 = undefined;
        var len: usize = 0;
        for (cells.fg_rows) |row| {
            for (row.items) |item| {
                expected[len] = item.grid_pos[0];
                len += 1;
            }
        }

        try testing.expectEqualSlices(u16, expected[0..len], slot.data[0..slot.len]);
    }
}

test "resizing cell contents invalidates all slot offsets" {
    const testing = std.testing;
    var cells: Contents = .{};
    defer cells.deinit(testing.allocator);
    try cells.resize(testing.allocator, .{ .rows = 4, .columns = 2 });
    const slot = cells.revision;

    try cells.resize(testing.allocator, .{ .rows = 2, .columns = 4 });
    cells.fg_rows[2].appendAssumeCapacity(std.mem.zeroes(shaderpkg.CellText));
    cells.rowRebuilt(1, 0);
    try testing.expectEqual(Contents.Upload{
        .bg = .{ .start = 0, .end = 8 },
        .fg = .{ .start = 0, .end = 4 },
        .fg_count = 1,
    }, cells.uploadSince(slot).?);
}

/// Returns true if a codepoint for a cell is a covering character. A covering
/// character is a character that covers the entire cell. This is used to
/// make window-padding-color=extend work better. See #2099.
pub fn isCovering(cp: u21) bool {
    return switch (cp) {
        // U+2588 FULL BLOCK
        0x2588 => true,

        else => false,
    };
}

/// Returns true of the codepoint is a "symbol-like" character, which
/// for now we define as anything in a private use area, and anything
/// in several unicode blocks:
/// - Arrows
/// - Dingbats
/// - Emoticons
/// - Miscellaneous Symbols
/// - Enclosed Alphanumerics
/// - Enclosed Alphanumeric Supplement
/// - Miscellaneous Symbols and Pictographs
/// - Transport and Map Symbols
///
/// In the future it may be prudent to expand this to encompass more
/// symbol-like characters, and/or exclude some PUA sections.
pub fn isSymbol(cp: u21) bool {
    return symbols.get(cp);
}

/// Returns the appropriate `constraint_width` for
/// the provided cell when rendering its glyph(s).
pub fn constraintWidth(
    raw_slice: []const terminal.page.Cell,
    x: usize,
    cols: usize,
) u2 {
    const cell = raw_slice[x];
    const cp = cell.codepoint();

    const grid_width = cell.gridWidth();

    // If the grid width of the cell is 2, the constraint
    // width will always be 2, so we can just return early.
    if (grid_width > 1) return grid_width;

    // We allow "symbol-like" glyphs to extend to 2 cells wide if there's
    // space, and if the previous glyph wasn't also a symbol. So if this
    // codepoint isn't a symbol then we can return the grid width.
    if (!isSymbol(cp)) return grid_width;

    // If we are at the end of the screen it must be constrained to one cell.
    if (x == cols - 1) return 1;

    // If we have a previous cell and it was a symbol then we need
    // to also constrain. This is so that multiple PUA glyphs align.
    // This does not apply if the previous symbol is a graphics
    // element such as a block element or Powerline glyph.
    if (x > 0) {
        const prev_cp = raw_slice[x - 1].codepoint();
        if (isSymbol(prev_cp) and !isGraphicsElement(prev_cp)) {
            return 1;
        }
    }

    // If the next cell is whitespace, then we
    // allow the glyph to be up to two cells wide.
    const next_cp = raw_slice[x + 1].codepoint();
    if (next_cp == 0 or isSpace(next_cp)) return 2;

    // Otherwise, this has to be 1 cell wide.
    return 1;
}

/// Whether min contrast should be disabled for a given glyph. True
/// for graphics elements such as blocks and Powerline glyphs.
pub fn noMinContrast(cp: u21) bool {
    return isGraphicsElement(cp);
}

// Some general spaces, others intentionally kept
// to force the font to render as a fixed width.
fn isSpace(char: u21) bool {
    return switch (char) {
        0x0020, // SPACE
        0x2002, // EN SPACE
        => true,
        else => false,
    };
}

/// Returns true if the codepoint is used for terminal graphics, such
/// as box drawing characters, block elements, and Powerline glyphs.
fn isGraphicsElement(char: u21) bool {
    return isBoxDrawing(char) or isBlockElement(char) or isLegacyComputing(char) or isPowerline(char);
}

// Returns true if the codepoint is a box drawing character.
fn isBoxDrawing(char: u21) bool {
    return switch (char) {
        0x2500...0x257F => true,
        else => false,
    };
}

// Returns true if the codepoint is a block element.
fn isBlockElement(char: u21) bool {
    return switch (char) {
        0x2580...0x259F => true,
        else => false,
    };
}

// Returns true if the codepoint is in a Symbols for Legacy
// Computing block, including supplements.
fn isLegacyComputing(char: u21) bool {
    return switch (char) {
        0x1FB00...0x1FBFF => true,
        0x1CC00...0x1CEBF => true, // Supplement introduced in Unicode 16.0
        else => false,
    };
}

// Returns true if the codepoint is a part of the Powerline range.
fn isPowerline(char: u21) bool {
    return switch (char) {
        0xE0B0...0xE0D7 => true,
        else => false,
    };
}

test Contents {
    const testing = std.testing;
    const alloc = testing.allocator;

    const rows = 10;
    const cols = 10;

    var c: Contents = .{};
    try c.resize(alloc, .{ .rows = rows, .columns = cols });
    defer c.deinit(alloc);

    // We should start off empty after resizing.
    for (0..rows) |y| {
        try testing.expect(c.fg_rows[y + 1].items.len == 0);
        for (0..cols) |x| {
            try testing.expectEqual(.{ 0, 0, 0, 0 }, c.bgCell(y, x).*);
        }
    }
    // And the cursor row should have a capacity of 1 and also be empty.
    try testing.expect(c.fg_rows[0].capacity == 1);
    try testing.expect(c.fg_rows[0].items.len == 0);

    // Add some contents.
    const bg_cell: shaderpkg.CellBg = .{ 0, 0, 0, 1 };
    const fg_cell: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 4, 1 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.bgCell(1, 4).* = bg_cell;
    try c.add(alloc, .text, fg_cell);
    try testing.expectEqual(bg_cell, c.bgCell(1, 4).*);
    // The fg row index is offset by 1 because of the cursor list.
    try testing.expectEqual(fg_cell, c.fg_rows[2].items[0]);

    // And we should be able to clear it.
    c.clear(1);
    for (0..rows) |y| {
        try testing.expect(c.fg_rows[y + 1].items.len == 0);
        for (0..cols) |x| {
            try testing.expectEqual(.{ 0, 0, 0, 0 }, c.bgCell(y, x).*);
        }
    }

    // Add a block cursor.
    const cursor_cell: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .bools = .{ .is_cursor_glyph = true },
        .grid_pos = .{ 2, 3 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.setCursor(cursor_cell, .block);
    try testing.expectEqual(cursor_cell, c.fg_rows[0].items[0]);
    try testing.expectEqual(cursor_cell, c.getCursorGlyph().?);

    // And remove it.
    c.setCursor(null, null);
    try testing.expectEqual(0, c.fg_rows[0].items.len);
    try testing.expect(c.getCursorGlyph() == null);

    // Add a hollow cursor.
    c.setCursor(cursor_cell, .block_hollow);
    try testing.expectEqual(cursor_cell, c.fg_rows[rows + 1].items[0]);
    try testing.expectEqual(cursor_cell, c.getCursorGlyph().?);
}

test "Contents resize grows and shrinks" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Contents = .{};
    defer c.deinit(alloc);

    try c.resize(alloc, .{ .rows = 2, .columns = 2 });
    var cell: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 1, 1 },
        .color = .{ 0, 0, 0, 1 },
    };
    try c.add(alloc, .text, cell);
    c.bgCell(1, 1).* = .{ 0, 0, 0, 1 };
    c.setCursor(cell, .bar);

    try c.resize(alloc, .{ .rows = 3, .columns = 4 });
    try testing.expectEqual(.{ 0, 0, 0, 0 }, c.bgCell(1, 1).*);
    try testing.expectEqual(@as(usize, 0), c.fg_rows[2].items.len);
    try testing.expectEqual(@as(?shaderpkg.CellText, null), c.getCursorGlyph());
    cell.grid_pos = .{ 3, 2 };
    try c.add(alloc, .text, cell);

    try c.resize(alloc, .{ .rows = 1, .columns = 1 });
    cell.grid_pos = .{ 0, 0 };
    try c.add(alloc, .text, cell);
}

test "Contents clear retains other content" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const rows = 10;
    const cols = 10;

    var c: Contents = .{};
    try c.resize(alloc, .{ .rows = rows, .columns = cols });
    defer c.deinit(alloc);

    // Set some contents
    // bg and fg cells in row 1
    const bg_cell_1: shaderpkg.CellBg = .{ 0, 0, 0, 1 };
    const fg_cell_1: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 4, 1 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.bgCell(1, 4).* = bg_cell_1;
    try c.add(alloc, .text, fg_cell_1);
    // bg and fg cells in row 2
    const bg_cell_2: shaderpkg.CellBg = .{ 0, 0, 0, 1 };
    const fg_cell_2: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 4, 2 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.bgCell(2, 4).* = bg_cell_2;
    try c.add(alloc, .text, fg_cell_2);

    // Clear row 1, this should leave row 2 untouched
    c.clear(1);

    // Row 2 should still contain its cells.
    try testing.expectEqual(bg_cell_2, c.bgCell(2, 4).*);
    // Fg row index is +1 because of cursor list at start
    try testing.expectEqual(fg_cell_2, c.fg_rows[3].items[0]);
}

test "Contents clear last added content" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const rows = 10;
    const cols = 10;

    var c: Contents = .{};
    try c.resize(alloc, .{ .rows = rows, .columns = cols });
    defer c.deinit(alloc);

    // Set some contents
    // bg and fg cells in row 1
    const bg_cell_1: shaderpkg.CellBg = .{ 0, 0, 0, 1 };
    const fg_cell_1: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 4, 1 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.bgCell(1, 4).* = bg_cell_1;
    try c.add(alloc, .text, fg_cell_1);
    // bg and fg cells in row 2
    const bg_cell_2: shaderpkg.CellBg = .{ 0, 0, 0, 1 };
    const fg_cell_2: shaderpkg.CellText = .{
        .atlas = .grayscale,
        .grid_pos = .{ 4, 2 },
        .color = .{ 0, 0, 0, 1 },
    };
    c.bgCell(2, 4).* = bg_cell_2;
    try c.add(alloc, .text, fg_cell_2);

    // Clear row 2, this should leave row 1 untouched
    c.clear(2);

    // Row 1 should still contain its cells.
    try testing.expectEqual(bg_cell_1, c.bgCell(1, 4).*);
    // Fg row index is +1 because of cursor list at start
    try testing.expectEqual(fg_cell_1, c.fg_rows[2].items[0]);
}

test "Contents with zero-sized screen" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var c: Contents = .{};
    defer c.deinit(alloc);

    c.setCursor(null, null);
    try testing.expect(c.getCursorGlyph() == null);
}

test "Cell constraint widths" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var t: terminal.Terminal = try .init(testing.io, alloc, .{
        .cols = 4,
        .rows = 1,
    });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();

    var state: terminal.RenderState = .empty;
    defer state.deinit(alloc);

    // for each case, the numbers in the comment denote expected
    // constraint widths for the symbol-containing cells

    // symbol->nothing: 2
    {
        t.fullReset();
        s.nextSlice("");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }

    // symbol->character: 1
    {
        t.fullReset();
        s.nextSlice("z");
        try state.update(alloc, &t);
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }

    // symbol->space: 2
    {
        t.fullReset();
        s.nextSlice(" z");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }
    // symbol->no-break space: 1
    {
        t.fullReset();
        s.nextSlice("\u{00a0}z");
        try state.update(alloc, &t);
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }

    // symbol->end of row: 1
    {
        t.fullReset();
        s.nextSlice("   ");
        try state.update(alloc, &t);
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            3,
            state.cols,
        ));
    }

    // character->symbol: 2
    {
        t.fullReset();
        s.nextSlice("z");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            1,
            state.cols,
        ));
    }

    // symbol->symbol: 1,1
    {
        t.fullReset();
        s.nextSlice("");
        try state.update(alloc, &t);
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            1,
            state.cols,
        ));
    }

    // symbol->space->symbol: 2,2
    {
        t.fullReset();
        s.nextSlice(" ");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            2,
            state.cols,
        ));
    }

    // symbol->powerline: 1  (dedicated test because powerline is special-cased in cellpkg)
    {
        t.fullReset();
        s.nextSlice("");
        try state.update(alloc, &t);
        try testing.expectEqual(1, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }

    // powerline->symbol: 2  (dedicated test because powerline is special-cased in cellpkg)
    {
        t.fullReset();
        s.nextSlice("");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            1,
            state.cols,
        ));
    }

    // powerline->nothing: 2  (dedicated test because powerline is special-cased in cellpkg)
    {
        t.fullReset();
        s.nextSlice("");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }

    // powerline->space: 2  (dedicated test because powerline is special-cased in cellpkg)
    {
        t.fullReset();
        s.nextSlice(" z");
        try state.update(alloc, &t);
        try testing.expectEqual(2, constraintWidth(
            state.row_data.get(0).cells.items(.raw),
            0,
            state.cols,
        ));
    }
}
