//! A compressed terminal page which retains its resident virtual mapping.
//!
//! Terminal pages have two kinds of state: the large `Page.memory` allocation
//! and a comparatively small `Page` value containing offsets, dimensions,
//! dirty state, and allocator metadata. Not all of the latter state lives in
//! the backing memory, so preserving only the memory bytes is insufficient.
//! We preserve the complete `Page` value instead. This follows the same model
//! as `Page.cloneBuf`: page internals use offsets, so a shallow page copy remains
//! valid when its memory contents are restored at the same address.
//!
//! The resident memory is deliberately not freed by this type. `PageList`
//! keeps the virtual range allocated while asking the operating system to
//! discard its physical pages. Keeping the range has two useful properties:
//! the embedded page never contains a dangling pointer, and restoring the page
//! does not require a fallible allocation.
//!
//! The intended state transition is:
//!
//! 1. Create this value while the source page is exclusively accessible and
//!    resident. This leaves the source mapping in plane order.
//! 2. Ask the OS to decommit the source page's memory.
//! 3. Replace the PageList node's resident state with this value.
//! 4. To restore, recommit the retained range and call `restore`.
//! 5. After committing the resident state, call `deinit` to free the encoded
//!    bytes and optional search filter.
//!
//! If decommit is unavailable or fails, the caller must abandon the compressed
//! candidate, restoring cell order before making the resident page accessible
//! again. This type does not perform any virtual-memory operations itself.
//!
//! The planned native implementation uses `MADV_DONTNEED` on Linux and pairs
//! `MADV_FREE_REUSABLE` with `MADV_FREE_REUSE` on Darwin. Targets without a
//! reliable retained-mapping decommit operation should leave page compression
//! disabled rather than free and later reallocate the resident memory.
const Page = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pagepkg = @import("../page.zig");
const Cell = pagepkg.Cell;
const TerminalPage = pagepkg.Page;
const lz4 = @import("lz4.zig");
const planes = @import("planes.zig");

comptime {
    assert(@sizeOf(Cell) == planes.cell_bytes);
}

/// Complete page metadata together with the retained resident mapping.
///
/// The bytes in `page.memory` may have been discarded by the OS while this
/// value is in compressed state. They must not be read until `restore` has
/// successfully decoded the page.
page: TerminalPage,

/// Exact raw LZ4 block for `page.memory` with the cell bytes shuffled.
encoded: []u8,

/// Optional bitmap built on demand from a reverse search's formatted text.
search_filter: ?[*]u64 = null,

/// Log2 of the bitmap's length in words. Only used when the pointer is set.
filter_log_len: u4 = 0,

/// Facts about the page contents, so that callers can skip the page without
/// decoding it.
summary: Summary,

/// Allocator which owns the encoded block and its optional search filter.
///
/// The allocator's backing state must outlive this compressed page. Storing
/// the allocator here lets a PageList node restore and discard its compressed
/// state without needing a reference back to the PageList.
alloc: Allocator,

/// What the rows and cells of a compressed page contain. The page is
/// immutable while compressed, so this never goes stale.
pub const Summary = packed struct(u8) {
    /// The last row soft wraps into the next page.
    last_row_wrapped: bool,

    /// Some row has a semantic prompt mark other than `.none`.
    has_prompt: bool,

    /// Every cell has the `.output` semantic content.
    output_only: bool,

    /// Some cell has text other than a space or a tab.
    has_ink: bool,

    _padding: u4 = 0,

    fn init(page: *const TerminalPage) Summary {
        var result: Summary = .{
            .last_row_wrapped = page.size.rows > 0 and page.getRow(page.size.rows - 1).wrap,
            .has_prompt = false,
            .output_only = true,
            .has_ink = false,
        };
        for (0..page.size.rows) |y| {
            const row = page.getRow(y);
            if (row.semantic_prompt != .none) result.has_prompt = true;

            const cells = page.getCells(row);
            if (result.output_only) result.output_only = Cell.isOutputAll(cells);
            if (!result.has_ink and !row.blank) result.has_ink = Cell.hasInkAny(cells);
        }
        return result;
    }
};

/// The ASCII bigrams and trigrams in a page's reversed search text. A set
/// bit only means possibly present; an unset bit proves absence.
pub const SearchFilter = struct {
    const bitmap_words = (64 * 1024) / @bitSizeOf(u64);
    const min_words = 512 / @bitSizeOf(u64);
    const lanes = std.simd.suggestVectorLength(u32) orelse 1;
    const Bytes = @Vector(lanes, u8);
    const Keys = @Vector(lanes, u32);
    const Hashes = @Vector(lanes, u16);

    inline fn pairKey(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
        const T = @TypeOf(a);
        return (a *% constant(T, 256)) | b | constant(T, 1 << 16);
    }

    inline fn tripleKey(pair: anytype, c: @TypeOf(pair)) @TypeOf(pair) {
        return (pair *% constant(@TypeOf(pair), 256)) | c;
    }

    inline fn constant(comptime T: type, comptime value: comptime_int) T {
        return if (@typeInfo(T) == .vector) @splat(value) else value;
    }

    inline fn mix(key: anytype) @TypeOf(key) {
        const T = @TypeOf(key);
        const mixed = key *% constant(T, 0x9E37_79B1);
        const high = if (@typeInfo(T) == .vector) mixed >> constant(T, 16) else mixed >> 16;
        return mixed ^ high;
    }

    inline fn lowerPair(a: u8, b: u8) u32 {
        return pairKey(@as(u32, std.ascii.toLower(a)), @as(u32, std.ascii.toLower(b)));
    }

    /// Hash one bigram or trigram in the order it appears in the window.
    pub fn hashGram(gram: []const u8) u16 {
        assert(gram.len == 2 or gram.len == 3);
        const pair = lowerPair(gram[0], gram[1]);
        return @truncate(mix(if (gram.len == 2) pair else tripleKey(pair, std.ascii.toLower(gram[2]))));
    }

    /// Hash all longest usable ASCII n-grams in the needle's stored order,
    /// once per search. Newline needles can cross otherwise skippable
    /// boundaries, and a single ASCII byte does not have a bigram.
    pub fn hashNeedle(alloc: Allocator, needle: []const u8) Allocator.Error![]u16 {
        var longest: u2 = 0;
        var len: u2 = 0;
        var count: usize = 0;
        for (needle) |byte| {
            if (byte == '\n') return &.{};
            len = if (byte < 0x80) len +| 1 else 0;
            if (len < 2 or len < longest) continue;
            if (len > longest) {
                longest = len;
                count = 0;
            }
            count += 1;
        }
        if (count == 0) return &.{};

        const hashes = try alloc.alloc(u16, count);
        len = 0;
        var i: usize = 0;
        for (needle, 0..) |byte, end| {
            len = if (byte < 0x80) len +| 1 else 0;
            if (len < longest) continue;
            hashes[i] = hashGram(needle[end + 1 - longest .. end + 1]);
            i += 1;
        }
        return hashes;
    }

    inline fn bit(hash: u16) u64 {
        return @as(u64, 1) << @as(u6, @truncate(hash));
    }

    pub fn excludes(bitmap: []const u64, hashes: []const u16) bool {
        if (bitmap.len == 0) return false;
        const mask = bitmap.len - 1;
        for (hashes) |hash| {
            if (bitmap[(@as(usize, hash) >> 6) & mask] & bit(hash) == 0) return true;
        }
        return false;
    }

    const Bitmap = struct {
        words: [bitmap_words]u64 = @splat(0),

        inline fn mark(self: *Bitmap, hash: u16) void {
            self.words[hash >> 6] |= bit(hash);
        }

        /// The window may wrap in its ring. Hash all contiguous grams in
        /// each part, then include the at most three grams crossing the split.
        fn add(self: *Bitmap, text: [2][]const u8) void {
            const a, const b = text;
            self.addContiguous(a);
            self.addContiguous(b);
            if (a.len == 0 or b.len == 0) return;

            const pair = lowerPair(a[a.len - 1], b[0]);
            self.mark(@truncate(mix(pair)));
            if (a.len >= 2) {
                const previous = lowerPair(a[a.len - 2], a[a.len - 1]);
                self.mark(@truncate(mix(tripleKey(previous, std.ascii.toLower(b[0])))));
            }
            if (b.len >= 2)
                self.mark(@truncate(mix(tripleKey(pair, std.ascii.toLower(b[1])))));
        }

        inline fn loadLower(text: *const [lanes]u8) Keys {
            const bytes: Bytes = text.*;
            const upper = bytes -% @as(Bytes, @splat('A')) <= @as(Bytes, @splat('Z' - 'A'));
            return @intCast(bytes | @select(u8, upper, @as(Bytes, @splat(0x20)), @as(Bytes, @splat(0))));
        }

        fn addContiguous(self: *Bitmap, text: []const u8) void {
            // Probes use only ASCII grams. We can mark non-ASCII grams
            // too, without per-byte checks: they can only add set bits.
            var i: usize = 0;
            if (comptime lanes > 1) {
                while (text.len - i >= lanes + 2) : (i += lanes) {
                    const a = loadLower(text[i..][0..lanes]);
                    const b = loadLower(text[i + 1 ..][0..lanes]);
                    const c = loadLower(text[i + 2 ..][0..lanes]);
                    const pairs = pairKey(a, b);
                    const hashes2: Hashes = @truncate(mix(pairs));
                    const hashes3: Hashes = @truncate(mix(tripleKey(pairs, c)));
                    inline for (0..lanes) |lane| {
                        self.mark(hashes2[lane]);
                        self.mark(hashes3[lane]);
                    }
                }
            }
            self.addScalar(text[i..]);
        }

        fn addScalar(self: *Bitmap, text: []const u8) void {
            if (text.len < 2) return;
            for (0..text.len - 2) |i| {
                const pair = lowerPair(text[i], text[i + 1]);
                self.mark(@truncate(mix(pair)));
                self.mark(@truncate(mix(tripleKey(pair, std.ascii.toLower(text[i + 2])))));
            }
            self.mark(hashGram(text[text.len - 2 ..]));
        }

        /// Folding discards one high hash bit. OR both halves so it cannot
        /// turn a bit for a present n-gram off.
        fn fold(self: *Bitmap) []const u64 {
            var len: usize = self.words.len;
            while (len > min_words) {
                const half = len / 2;
                const lower = self.words[0..half];
                const upper = self.words[half..len];
                var set_bits: usize = 0;
                for (lower, upper) |lo, hi| set_bits += @popCount(lo | hi);
                if (set_bits * 5 >= half * @bitSizeOf(u64) * 2) break;
                for (lower, upper) |*lo, hi| lo.* |= hi;
                len = half;
            }
            return self.words[0..len];
        }
    };

    noinline fn retain(alloc: Allocator, text: [2][]const u8, budget: usize) ?[]u64 {
        var bitmap: Bitmap = .{};
        bitmap.add(text);
        const folded = bitmap.fold();
        if (folded.len * @sizeOf(u64) > budget) return null;
        return alloc.dupe(u64, folded) catch null;
    }
};

/// Borrow the current bitmap. An empty slice means filtering is unavailable.
pub fn searchFilter(self: *const Page) []const u64 {
    const ptr = self.search_filter orelse return &.{};
    return ptr[0 .. @as(usize, 1) << self.filter_log_len];
}

/// Attach a bitmap of the full page text in reverse search order. The caller
/// must hold the lock protecting the owning PageList.
pub fn cacheSearchFilter(self: *Page, text: [2][]const u8) void {
    if (self.search_filter != null) return;
    const budget = maxPayloadBytes(self.page.memory.len) - self.encoded.len;
    if (budget < SearchFilter.min_words * @sizeOf(u64)) return;

    const bitmap = SearchFilter.retain(self.alloc, text, budget) orelse return;
    self.filter_log_len = @intCast(std.math.log2_int(usize, bitmap.len));
    self.search_filter = bitmap.ptr;
}

/// The savings comparison is strict, including both representation structs.
fn maxPayloadBytes(raw_len: usize) usize {
    return raw_len -| (@sizeOf(Page) - @sizeOf(TerminalPage) + 1);
}

/// Return the largest scratch buffer that can produce a useful compressed
/// representation for `raw_len` bytes.
///
/// This is deliberately smaller than the general LZ4 compression bound. The
/// compressed representation has metadata overhead, so an encoded block
/// larger than this buffer cannot reduce resident memory. Limiting it lets a
/// PageList borrow a standard page-pool item as scratch instead of retaining a
/// larger, compression-bound allocation.
///
/// Callers are expected to reuse the scratch memory when practical. The
/// scratch buffer and hash table are never retained by this type.
pub fn requiredScratch(raw_len: usize) lz4.CompressError!usize {
    // Validate the codec's input limit before doing arithmetic based on the
    // raw size. The bound itself is intentionally not returned; see above.
    _ = try lz4.compressBound(raw_len);

    return maxPayloadBytes(raw_len);
}

pub const CellRegion = planes.Region;

fn cellRegion(page: *const TerminalPage) CellRegion {
    return .{
        .start = page.cells.offset,
        // Capacity, not live dimensions: even unused cells are part of the
        // snapshot. Row headers may be reordered without moving any cells.
        .len = @as(usize, page.capacity.cols) * @as(usize, page.capacity.rows) * @sizeOf(Cell),
    };
}

/// Create a compressed candidate while holding exclusive access to `source`.
///
/// The output scratch must be at least `requiredScratch(source.memory.len)`
/// bytes and must not overlap the backing memory. `source` keeps ownership
/// of that mapping. On success its cells remain in plane order: the caller
/// must publish the compressed state (normally after decommitting the mapping)
/// or call `abandon` before the page can be accessed again. On null or error
/// the original contents are restored before returning. The allocator that
/// owns the encoded block must outlive the candidate.
///
/// Returns null if retaining the compressed representation would not use less
/// memory than the resident representation. An `OutputTooSmall` result from
/// the codec also means the encoding crossed that break-even point and is
/// therefore returned as null. This comparison includes the in-memory size of
/// both representation structs but does not include allocator metadata or the
/// retained virtual address range.
pub fn init(
    alloc: Allocator,
    source: *TerminalPage,
    scratch: []u8,
    table: *lz4.HashTable,
) (Allocator.Error || lz4.CompressError)!?Page {
    const required = try requiredScratch(source.memory.len);
    if (scratch.len < required) return error.OutputTooSmall;
    if (required == 0) return null;

    // Page memory is an opaque snapshot containing structs whose padding has
    // no semantic value. Assigning those structs can leave their padding
    // undefined in Memcheck even though every byte is addressable and must be
    // preserved by compression. Mark the complete byte representation as
    // defined at this boundary so that undefined padding does not propagate
    // through the codec and obscure real Valgrind failures.
    if (std.valgrind.runningOnValgrind() > 0)
        std.valgrind.memcheck.makeMemDefined(source.memory);

    const summary: Summary = .init(source);
    const cells = cellRegion(source);
    cells.shuffle(source.memory);
    var keep_shuffled = false;
    defer if (!keep_shuffled) cells.unshuffle(source.memory);

    const encoded = try encodeMemory(source.memory, scratch[0..required], table) orelse return null;
    assert(@sizeOf(Page) + encoded.len <
        @sizeOf(TerminalPage) + source.memory.len);
    const owned = try alloc.dupe(u8, encoded);
    keep_shuffled = true;

    return .{
        .page = source.*,
        .encoded = owned,
        .summary = summary,
        .alloc = alloc,
    };
}

/// Encode memory whose cells are already in plane order. The caller must
/// size the scratch to the profitability limit returned by `requiredScratch`.
/// A useful result borrows that scratch.
pub fn encodeMemory(
    memory: []const u8,
    scratch: []u8,
    table: *lz4.HashTable,
) lz4.CompressError!?[]const u8 {
    const encoded_len = lz4.compress(memory, scratch, table) catch |err| switch (err) {
        // The buffer meets the caller contract; a larger encoding would not
        // save memory compared with retaining the resident representation.
        error.OutputTooSmall => return null,
        error.InputTooLarge => return err,
    };
    return scratch[0..encoded_len];
}

/// Decode to an exact-size buffer, then restore cell order. The caller
/// supplies the cell region in that buffer from the retained page layout;
/// encoded bytes never control the shuffle bounds.
pub fn decodeMemory(encoded: []const u8, memory: []u8, cells: CellRegion) lz4.DecompressError!void {
    _ = try lz4.decompress(encoded, memory);
    cells.unshuffle(memory);
}

/// Reject a candidate from `init` while its mapping still contains the
/// shuffled bytes. Restore cell order without decoding or allocating.
pub fn abandon(self: *Page) void {
    cellRegion(&self.page).unshuffle(self.page.memory);
    self.deinit();
}

/// Free the encoded block and its optional search filter.
///
/// This intentionally does not free `page.memory`. The PageList node which
/// supplied the source page continues to own that pool or heap allocation.
pub fn deinit(self: *Page) void {
    self.alloc.free(self.searchFilter());
    self.alloc.free(self.encoded);
    self.* = undefined;
}

/// Restore the embedded terminal page into its retained resident mapping.
///
/// The caller needs exclusive access to `page.memory` and must recommit it
/// first on platforms that require explicit recommit. The compressed value
/// remains valid whether decoding succeeds or fails, allowing the caller to
/// retry or discard it. On success the returned page aliases the same
/// resident mapping; it does not own a new allocation.
pub fn restore(self: *const Page) lz4.DecompressError!TerminalPage {
    const result = self.page;
    try decodeMemory(self.encoded, result.memory, cellRegion(&result));
    return result;
}

/// Clone this page into caller-owned memory without restoring its mapping.
///
/// `memory` must be at least as large as the retained page mapping. Decoding
/// writes only to that buffer. Callers with separate buffers can clone
/// concurrently as long as the encoded data remains alive and immutable.
/// The returned Page borrows `memory`; the caller must keep it alive for the
/// Page's lifetime and release it directly rather than calling `TerminalPage.deinit`.
pub fn cloneBuf(
    self: *const Page,
    memory: []align(std.heap.page_size_min) u8,
) lz4.DecompressError!TerminalPage {
    assert(memory.len >= self.page.memory.len);

    // Page internals are offsets into the backing buffer, so all metadata can
    // be copied verbatim when paired with an equally laid-out mapping.
    var result = self.page;
    result.memory = memory[0..self.page.memory.len];
    try decodeMemory(self.encoded, result.memory, cellRegion(&result));
    return result;
}

test "compressed Page retained mapping round trip" {
    const testing = std.testing;

    var resident = try TerminalPage.init(.{
        .cols = 12,
        .rows = 9,
        .styles = 8,
        .grapheme_bytes = 128,
        .string_bytes = 128,
    });
    defer resident.deinit();
    resident.size = .{ .cols = 10, .rows = 7 };
    resident.dirty = true;

    // Put state in both the backing memory and the Page value. In particular,
    // the style and hyperlink sets retain live counters outside Page.memory.
    const rac = resident.getRowAndCell(2, 3);
    rac.cell.* = .init('A');
    try resident.appendGrapheme(rac.row, rac.cell, 0x0301);

    const style_id = try resident.styles.add(resident.memory, .{ .flags = .{
        .bold = true,
    } });
    rac.cell.style_id = style_id;
    rac.row.styled = true;

    const hyperlink_id = try resident.insertHyperlink(.{
        .id = .{ .explicit = "compressed-page" },
        .uri = "https://ghostty.org/docs",
    });
    try resident.setHyperlink(rac.row, rac.cell, hyperlink_id);
    try resident.verifyIntegrity(testing.allocator);

    const expected = try testing.allocator.dupe(u8, resident.memory);
    defer testing.allocator.free(expected);
    if (std.valgrind.runningOnValgrind() > 0) {
        // This snapshot deliberately includes semantically irrelevant struct
        // padding so the round trip can compare the complete representation.
        std.valgrind.memcheck.makeMemDefined(expected);
    }
    const memory_ptr = resident.memory.ptr;
    const memory_len = resident.memory.len;

    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;
    var compressed = (try Page.init(
        testing.allocator,
        &resident,
        scratch,
        &table,
    )).?;
    defer compressed.deinit();

    try testing.expectEqual(memory_ptr, compressed.page.memory.ptr);
    try testing.expectEqual(memory_len, compressed.page.memory.len);
    try testing.expect(compressed.encoded.len < resident.memory.len);
    const expected_encoded = try testing.allocator.dupe(u8, compressed.encoded);
    defer testing.allocator.free(expected_encoded);
    try testing.expectEqual(Summary{
        .last_row_wrapped = false,
        .has_prompt = false,
        .output_only = true,
        .has_ink = true,
    }, compressed.summary);

    // Virtual-memory operations belong to PageList, so clearing the contents
    // models a successful decommit: none of the resident bytes remain.
    @memset(resident.memory, 0);

    // A clone decodes into independent storage for read-only consumers which
    // must not change the compressed representation. In particular, it does
    // not recommit or overwrite the retained source mapping.
    const clone_memory = try testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(std.heap.page_size_min),
        resident.memory.len,
    );
    defer testing.allocator.free(clone_memory);
    const cloned = try compressed.cloneBuf(clone_memory);
    try testing.expect(cloned.memory.ptr != memory_ptr);
    try testing.expect(std.mem.allEqual(u8, resident.memory, 0));
    try testing.expectEqualSlices(u8, expected_encoded, compressed.encoded);
    try testing.expectEqualSlices(u8, expected, cloned.memory);
    try testing.expectEqual(resident.size, cloned.size);
    try testing.expect(cloned.dirty);
    try cloned.verifyIntegrity(testing.allocator);

    const restored = try compressed.restore();
    try testing.expectEqual(memory_ptr, restored.memory.ptr);
    try testing.expectEqual(memory_len, restored.memory.len);
    try testing.expectEqualSlices(u8, expected, restored.memory);
    try testing.expectEqual(resident.size, restored.size);
    try testing.expect(restored.dirty);
    try restored.verifyIntegrity(testing.allocator);

    const restored_rac = restored.getRowAndCell(2, 3);
    try testing.expectEqualSlices(
        u21,
        &.{0x0301},
        restored.lookupGrapheme(restored_rac.cell).?,
    );
    try testing.expect(restored.styles.get(
        restored.memory,
        restored_rac.cell.style_id,
    ).flags.bold);

    const restored_hyperlink_id = restored.lookupHyperlink(restored_rac.cell).?;
    const restored_hyperlink = restored.hyperlink_set.get(
        restored.memory,
        restored_hyperlink_id,
    );
    try testing.expectEqualStrings(
        "https://ghostty.org/docs",
        restored_hyperlink.uri.slice(restored.memory),
    );
}

test "compressed Page requires the maximum useful scratch" {
    const testing = std.testing;

    var resident = try TerminalPage.init(.{ .cols = 4, .rows = 4 });
    defer resident.deinit();
    const expected = try testing.allocator.dupe(u8, resident.memory);
    defer testing.allocator.free(expected);

    const required = try requiredScratch(resident.memory.len);
    try testing.expectEqual(
        resident.memory.len - (@sizeOf(Page) - @sizeOf(TerminalPage)) - 1,
        required,
    );
    try testing.expect(required < try lz4.compressBound(resident.memory.len));

    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;

    try testing.expectError(error.OutputTooSmall, Page.init(
        testing.allocator,
        &resident,
        scratch[0 .. required - 1],
        &table,
    ));
    try testing.expectEqualSlices(u8, expected, resident.memory);
}

test "compressed Page rejects a representation without savings" {
    const testing = std.testing;

    var resident = try TerminalPage.init(.{
        .cols = 4,
        .rows = 4,
        .styles = 0,
        .grapheme_bytes = 0,
        .string_bytes = 0,
        .hyperlink_bytes = 0,
        .hyperlink_cells = 0,
    });
    defer resident.deinit();

    // Summary reads the live row headers before compression, including the
    // cell offsets. The rest of this fixture is opaque incompressible data.
    var prng = std.Random.DefaultPrng.init(0x4C5A_3402);
    prng.random().bytes(resident.memory[@as(usize, resident.size.rows) * @sizeOf(pagepkg.Row) ..]);
    const expected = try testing.allocator.dupe(u8, resident.memory);
    defer testing.allocator.free(expected);
    if (std.valgrind.runningOnValgrind() > 0)
        std.valgrind.memcheck.makeMemDefined(expected);

    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;
    var failing = testing.FailingAllocator.init(testing.allocator, .{
        .fail_index = 0,
    });

    try testing.expect((try Page.init(
        failing.allocator(),
        &resident,
        scratch,
        &table,
    )) == null);
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqualSlices(u8, expected, resident.memory);
}

test "compressed Page rolls back cells when its encoded allocation fails" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var resident: TerminalPage = try .init(.{ .cols = 23, .rows = 47 });
    defer resident.deinit();

    // Put distinct bytes in both a full plane block and the partial tail.
    resident.getRowAndCell(0, 0).cell.* = .init('A');
    resident.getRowAndCell(22, 46).cell.* = .init(0xC9);
    const expected = try alloc.dupe(u8, resident.memory);
    defer alloc.free(expected);
    if (std.valgrind.runningOnValgrind() > 0)
        std.valgrind.memcheck.makeMemDefined(expected);
    const scratch = try alloc.alloc(u8, try requiredScratch(resident.memory.len));
    defer alloc.free(scratch);
    var table: lz4.HashTable = undefined;
    var failing: testing.FailingAllocator = .init(alloc, .{ .fail_index = 0 });

    try testing.expectError(error.OutOfMemory, Page.init(failing.allocator(), &resident, scratch, &table));
    try testing.expectEqualSlices(u8, expected, resident.memory);
}

test "compressed Page can retry after malformed encoded data" {
    const testing = std.testing;

    var resident = try TerminalPage.init(.{ .cols = 8, .rows = 8 });
    defer resident.deinit();
    const expected = try testing.allocator.dupe(u8, resident.memory);
    defer testing.allocator.free(expected);

    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;
    var compressed = (try Page.init(
        testing.allocator,
        &resident,
        scratch,
        &table,
    )).?;
    defer compressed.deinit();

    const full_encoded = compressed.encoded;
    const first_byte = full_encoded[0];
    defer {
        compressed.encoded = full_encoded;
        compressed.encoded[0] = first_byte;
    }
    compressed.encoded = full_encoded[0..1];
    compressed.encoded[0] = 0xF0;

    const clone_memory = try testing.allocator.alignedAlloc(
        u8,
        .fromByteUnits(std.heap.page_size_min),
        resident.memory.len,
    );
    defer testing.allocator.free(clone_memory);
    try testing.expectError(
        error.TruncatedInput,
        compressed.cloneBuf(clone_memory),
    );
    try testing.expectError(error.TruncatedInput, compressed.restore());

    compressed.encoded = full_encoded;
    compressed.encoded[0] = first_byte;
    @memset(resident.memory, 0);
    const restored = try compressed.restore();
    try testing.expectEqualSlices(u8, expected, restored.memory);
}

test "compressed Page empty size and single-cell capacity round trip" {
    const testing = std.testing;
    var resident: TerminalPage = try .init(.{ .cols = 1, .rows = 1 });
    defer resident.deinit();
    resident.getRow(0).wrap = true;
    resident.size.rows = 0;

    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;
    var compressed = (try Page.init(testing.allocator, &resident, scratch, &table)).?;
    defer compressed.deinit();

    const expected = try testing.allocator.dupe(u8, resident.memory);
    defer testing.allocator.free(expected);
    @memset(resident.memory, 0);
    const restored = try compressed.restore();
    try testing.expectEqual(@as(usize, 0), restored.size.rows);
    try testing.expectEqual(Summary{
        .last_row_wrapped = false,
        .has_prompt = false,
        .output_only = true,
        .has_ink = false,
    }, compressed.summary);
    try testing.expectEqualSlices(u8, expected, restored.memory);
}

test "compressed Page planes reject wrong sizes and bound corrupted decodes" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0xCE11_4C5A);
    const random = prng.random();

    // Multiple plane blocks and a partial last one, with opaque bytes on
    // either side. The output has independent guard bytes for all decodes.
    const cells: CellRegion = .{ .start = 41, .len = 2151 * planes.cell_bytes };
    const raw_len = cells.start + cells.len + 37;
    const raw = try alloc.alloc(u8, raw_len);
    defer alloc.free(raw);
    @memset(raw, 0);
    random.bytes(raw[0..cells.start]);
    random.bytes(raw[cells.start + cells.len ..]);
    for (0..cells.len / planes.cell_bytes) |i| {
        const offset = cells.start + i * planes.cell_bytes;
        raw[offset] = random.int(u8);
        raw[offset + 1] = random.int(u2);
    }
    const encoded_buffer = try alloc.alloc(u8, try requiredScratch(raw_len));
    defer alloc.free(encoded_buffer);
    const transform = try alloc.alloc(u8, raw_len);
    defer alloc.free(transform);
    @memcpy(transform, raw);
    cells.shuffle(transform);
    const guarded = try alloc.alloc(u8, raw_len + 4);
    defer alloc.free(guarded);
    @memset(guarded, 0xA5);
    const output = guarded[2..][0..raw_len];

    var table: lz4.HashTable = undefined;
    const encoded = (try encodeMemory(transform, encoded_buffer, &table)).?;
    try decodeMemory(encoded, output, cells);
    try testing.expectEqualSlices(u8, raw, output);
    try testing.expectError(error.OutputTooSmall, decodeMemory(encoded, output[0 .. raw_len - 1], cells));
    try testing.expectError(error.OutputSizeMismatch, decodeMemory(encoded, guarded[2..][0 .. raw_len + 1], cells));
    @memset(guarded[raw_len + 2 ..], 0xA5);

    const mutated = try alloc.dupe(u8, encoded);
    defer alloc.free(mutated);
    for (0..48) |_| {
        const at = random.uintLessThan(usize, encoded.len);
        mutated[at] ^= @as(u8, 1) << random.int(u3);
        const len = if (random.boolean()) mutated.len else random.uintAtMost(usize, mutated.len);
        decodeMemory(mutated[0..len], output, cells) catch {};
        mutated[at] = encoded[at];
        try testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5 }, guarded[0..2]);
        try testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5 }, guarded[raw_len + 2 ..]);
    }
}

test "compressed Page summary" {
    const testing = std.testing;
    var page = try TerminalPage.init(.{ .cols = 20, .rows = 40 });
    defer page.deinit();
    page.size = .{ .cols = 20, .rows = 40 };

    try testing.expectEqual(Summary{
        .last_row_wrapped = false,
        .has_prompt = false,
        .output_only = true,
        .has_ink = false,
    }, Summary.init(&page));

    page.getRowAndCell(3, 5).cell.* = .init(' ');
    try testing.expect(!Summary.init(&page).has_ink);

    page.getRowAndCell(19, 39).cell.* = .init('x');
    page.getRowAndCell(18, 7).cell.semantic_content = .input;
    page.getRow(39).wrap = true;
    page.getRow(20).semantic_prompt = .prompt_continuation;
    try testing.expectEqual(Summary{
        .last_row_wrapped = true,
        .has_prompt = true,
        .output_only = false,
        .has_ink = true,
    }, Summary.init(&page));
}

test "vector search bitmap matches scalar across lengths, high bytes, and ring splits" {
    const testing = std.testing;
    var prng: std.Random.DefaultPrng = .init(0x103D_5EED);
    const random = prng.random();
    var sample: [130]u8 = undefined;
    for (&sample) |*byte| byte.* = random.int(u7);

    for (0..sample.len + 1) |len| {
        const text = sample[0..len];
        for (0..len + 1) |pos| {
            // Exercise every high-byte placement and the all-ASCII input.
            if (pos < len) text[pos] |= 0x80;
            const split = (pos * 7 + len / 2) % (len + 1);
            var scalar: SearchFilter.Bitmap = .{};
            scalar.addScalar(text);
            var vector: SearchFilter.Bitmap = .{};
            vector.add(.{ text[0..split], text[split..] });
            try testing.expectEqualSlices(u64, &scalar.words, &vector.words);
            if (pos < len) text[pos] &= 0x7F;
        }
    }
}

test "compressed page retains only its encoding until searched" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var resident: TerminalPage = try .init(.{ .cols = 20, .rows = 10 });
    defer resident.deinit();
    const scratch = try std.testing.allocator.alloc(u8, try requiredScratch(resident.memory.len));
    defer std.testing.allocator.free(scratch);
    var table: lz4.HashTable = undefined;
    var failing: testing.FailingAllocator = .init(alloc, .{ .fail_index = 1 });

    var compressed = (try Page.init(failing.allocator(), &resident, scratch, &table)).?;
    defer compressed.abandon();
    try testing.expectEqual(compressed.encoded.len, failing.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), compressed.searchFilter().len);
    try testing.expect(!failing.has_induced_failure);

    compressed.cacheSearchFilter(.{ "\n", &.{} });
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(compressed.encoded.len, failing.allocated_bytes);
    try testing.expectEqual(@as(usize, 0), compressed.searchFilter().len);
}
