//! Reversible byte shuffle for terminal cells. One block contains all first
//! bytes, then all second bytes, and so on. LZ4 sees the entire shuffled page
//! as a single stream and can still match across block boundaries.
const std = @import("std");
const assert = std.debug.assert;

pub const cell_bytes = 8;

// Each plane holds 1024 consecutive cell bytes, long enough to cover many
// terminal rows without taking a page-sized stack allocation for either
// direction. A block and its temporary copy together occupy 16 KiB.
const block_bytes = 8 * 1024;

pub const Region = struct {
    start: usize = 0,
    len: usize = 0,

    pub fn needsShuffle(self: Region) bool {
        return self.len > cell_bytes;
    }

    /// Permute the whole cells in this region in place. All other bytes
    /// remain unchanged.
    pub fn shuffle(self: Region, memory: []u8) void {
        if (self.needsShuffle()) self.transform(.to_planes, memory);
    }

    /// Undo the permutation without allocating or sharing scratch. When
    /// decoding, LZ4 must finish first because its matches refer to the
    /// shuffled bytes.
    pub fn unshuffle(self: Region, memory: []u8) void {
        if (self.needsShuffle()) self.transform(.to_cells, memory);
    }

    noinline fn transform(self: Region, comptime direction: Direction, memory: []u8) void {
        assert(self.len % cell_bytes == 0);
        var scratch: [block_bytes]u8 = undefined;
        var offset = self.start;
        const end = self.start + self.len;
        while (offset < end) {
            const len = @min(block_bytes, end - offset);
            const block = memory[offset..][0..len];
            @memcpy(scratch[0..len], block);
            transpose(direction, scratch[0..len], block);
            offset += len;
        }
    }
};

const Direction = enum { to_cells, to_planes };

// Keep the shuffles in 128-bit vectors; every intermediate fits in one
// native register on the common SIMD targets. Use bytes throughout, so lane
// order is memory order on both little- and big-endian systems.
const lanes = 16;
const Vector = @Vector(lanes, u8);
const vectorized = (std.simd.suggestVectorLength(u8) orelse 0) >= lanes;

inline fn transpose(comptime direction: Direction, input: []const u8, output: []u8) void {
    const count = input.len / cell_bytes;
    var i: usize = 0;
    if (comptime vectorized) {
        while (count - i >= lanes) : (i += lanes) {
            var vectors: [cell_bytes]Vector = undefined;
            inline for (0..cell_bytes) |j| {
                vectors[j] = input[vectorOffset(direction, count, i, j)..][0..lanes].*;
            }
            const transposed = transposeVectors(direction, vectors);
            inline for (0..cell_bytes) |j| {
                output[vectorOffset(opposite(direction), count, i, j)..][0..lanes].* = transposed[j];
            }
        }
    }

    // The last block can contain any number of whole cells. Neither the
    // vector loads nor the scalar tail touch the next plane or block.
    while (i < count) : (i += 1) {
        inline for (0..cell_bytes) |j| {
            const cell = i * cell_bytes + j;
            const plane = j * count + i;
            switch (direction) {
                .to_planes => output[plane] = input[cell],
                .to_cells => output[cell] = input[plane],
            }
        }
    }
}

inline fn opposite(comptime direction: Direction) Direction {
    return switch (direction) {
        .to_cells => .to_planes,
        .to_planes => .to_cells,
    };
}

inline fn vectorOffset(comptime direction: Direction, count: usize, i: usize, j: usize) usize {
    return switch (direction) {
        .to_cells => j * count + i,
        .to_planes => i * cell_bytes + j * lanes,
    };
}

inline fn transposeVectors(comptime direction: Direction, input: [cell_bytes]Vector) [cell_bytes]Vector {
    var vectors = input;
    // To recover cells, interlace pairs of planes, then pairs of 2-byte
    // groups, then pairs of 4-byte groups. Shuffling reverses those steps.
    const groups: [3]usize = if (direction == .to_cells) .{ 1, 2, 4 } else .{ 4, 2, 1 };
    inline for (groups) |group| {
        const previous = vectors;
        inline for (0..cell_bytes / (2 * group)) |pair| {
            const base = pair * 2 * group;
            inline for (0..group) |i| {
                inline for (0..2) |side| {
                    const indices: @Vector(lanes, i32) = comptime blk: {
                        var mask: [lanes]i32 = undefined;
                        for (&mask, 0..) |*index, lane| {
                            if (direction == .to_cells) {
                                const pos: i32 = @intCast(side * (lanes / 2) + lane / (2 * group) * group + lane % group);
                                index.* = if ((lane & group) == 0) pos else ~pos;
                            } else {
                                const pos: i32 = @intCast(lane % (lanes / 2) / group * (2 * group) + side * group + lane % group);
                                index.* = if (lane < lanes / 2) pos else ~pos;
                            }
                        }
                        break :blk mask;
                    };
                    switch (direction) {
                        .to_cells => vectors[base + 2 * i + side] = @shuffle(u8, previous[base + i], previous[base + group + i], indices),
                        .to_planes => vectors[base + side * group + i] = @shuffle(u8, previous[base + 2 * i], previous[base + 2 * i + 1], indices),
                    }
                }
            }
        }
    }
    return vectors;
}

/// Walk the layout independently, one byte at a time, including untouched
/// prefix and suffix bytes. Use the reference output to test the inverse
/// even if the forward transform is accidentally changed in the same way.
fn expectPermutation(input: []const u8, output: []u8, reference: []u8, cells: Region) !void {
    const end = cells.start + cells.len;
    @memcpy(reference[0..cells.start], input[0..cells.start]);
    @memcpy(reference[end..], input[end..]);
    const block_cells = block_bytes / cell_bytes;
    for (0..cells.len / cell_bytes) |cell| {
        const first = cell / block_cells * block_cells;
        const count = @min(block_cells, cells.len / cell_bytes - first);
        for (0..cell_bytes) |byte| {
            reference[cells.start + first * cell_bytes + byte * count + cell - first] =
                input[cells.start + cell * cell_bytes + byte];
        }
    }
    @memcpy(output, input);
    cells.shuffle(output);
    try std.testing.expectEqualSlices(u8, reference, output);
    cells.unshuffle(reference);
    try std.testing.expectEqualSlices(u8, input, reference);
}

fn runSuite(seed: u64, max_cells: usize, cases: usize) !void {
    const alloc = std.testing.allocator;
    const len = max_cells * cell_bytes + 64;
    const input = try alloc.alloc(u8, len);
    defer alloc.free(input);
    const output = try alloc.alloc(u8, len);
    defer alloc.free(output);
    const reference = try alloc.alloc(u8, len);
    defer alloc.free(reference);
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    random.bytes(input);
    const block_cells = block_bytes / cell_bytes;
    const sizes = [_]usize{
        0,               1,           2,               lanes - 1,           lanes,           lanes + 1,           2 * lanes - 1,
        block_cells - 1, block_cells, block_cells + 1, 2 * block_cells - 1, 2 * block_cells, 2 * block_cells + 1, max_cells,
    };
    for (sizes) |count| {
        try expectPermutation(input, output, reference, .{ .start = 3, .len = count * cell_bytes });
    }
    for (0..cases) |_| {
        const start = random.uintAtMost(usize, 32);
        const count = random.uintAtMost(usize, max_cells);
        try expectPermutation(input, output, reference, .{ .start = start, .len = count * cell_bytes });
    }
}

test "cell planes differential light" {
    try runSuite(0xCE11_0001, 3 * block_bytes / cell_bytes, 12);
}

test "cell planes differential exhaustive" {
    if (!std.testing.environ.containsConstant("GHOSTTY_LZ4_SLOW"))
        return error.SkipZigTest;
    for (0..4) |seed| try runSuite(0xCE11_1000 + seed, 512 * 1024 / cell_bytes, 128);
}
