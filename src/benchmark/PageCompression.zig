//! Benchmarks the page byte transform and LZ4 codec independently of terminal
//! page ownership, scheduling, and virtual memory operations.
//!
//! ## Input
//!
//! `--data` names a pre-generated raw byte corpus. The corpus is divided into
//! `--page-size` byte chunks, with a final short chunk retained when the file
//! size is not an exact multiple. The default page size is 400 KiB, matching a
//! standard terminal page in ReleaseFast builds on the current target.
//!
//! A raw dump of actual page backing memory is the most representative input:
//! it includes cells, rows, styles, graphemes, hyperlinks, allocator metadata,
//! and unused capacity exactly as the codec would see them. Keep such corpora
//! outside the repository and reuse the same file when comparing branches.
//! Use `--cols` for the cell layout of a standard scrollback page at that
//! width. For another capacity, supply both `--cols` and `--rows` (allocated
//! dimensions, not visible dimensions) and its exact `--page-size`. Chunk
//! boundaries must be exact, and all pages in a dump must share that layout.
//! Without `--cols`, the benchmark uses raw LZ4 so arbitrary files and
//! comparisons against the unshuffled baseline remain possible.
//!
//! ## Modes
//!
//! * `noop` walks the input chunks without invoking the codec. This measures the
//!   benchmark loop's minimum overhead.
//! * `compress` compresses every chunk into a compression-bound buffer.
//! * `store` retains useful blocks at their exact encoded sizes in a ring.
//! * `decompress` prepares useful blocks during setup, then decodes and
//!   restores cell order into a reusable output buffer.
//! * `report` prints retained payload sizes (raw for pages that do not meet
//!   the storage break-even limit). It is for ratios, not timing comparisons.
//!
//! Dataset loading, output allocation, and preparation of blocks for
//! decompression happen in `setup` and are outside `Benchmark`'s timed region.
//! The `compress` and `decompress` steps perform no allocation. `store`
//! deliberately performs encoded-block allocations and frees inside the timed
//! step; only its reusable workspace and ring metadata are prepared in setup.
//! With `--cols`, the encoding passes include copying the dump chunk into a
//! reusable buffer to preserve the corpus between passes. Use
//! `+scrollback-compression` to time in-place compression of live pages.
//! `hyperfine` still measures full process lifetime, so use `--loops` to
//! amortize setup and teardown when comparing small corpora.
//!
//! ## Examples
//!
//! Build benchmarks in ReleaseFast mode:
//!
//!     zig build -Demit-bench -Doptimize=ReleaseFast -Demit-macos-app=false
//!
//! Inspect the compression ratio of a page corpus:
//!
//!     ghostty-bench +page-compression --mode=report --cols=80 --data=pages.raw
//!
//! Measure the cost of exact encoded storage relative to the codec alone:
//!
//!     hyperfine --warmup 3 \
//!       'ghostty-bench +page-compression --mode=compress --cols=80 --loops=100 --data=pages.raw' \
//!       'ghostty-bench +page-compression --mode=store --cols=80 --loops=100 --data=pages.raw'
const PageCompression = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Benchmark = @import("Benchmark.zig");
const options = @import("options.zig");
const compress = @import("../terminal/compress.zig");
const CompressedPage = compress.Page;
const lz4 = compress.lz4;
const pagepkg = @import("../terminal/page.zig");
const compat_file = @import("../lib/compat/file.zig");
const global = @import("../global.zig");

const log = std.log.scoped(.@"page-compression-bench");

/// Prevent a malformed or accidentally enormous corpus from consuming
/// unbounded memory during benchmark setup.
const max_data_size = 64 * 1024 * 1024;

alloc: Allocator,
opts: Options,

/// Complete contents of the input corpus. Individual pages are slices into
/// this allocation, so it remains alive until teardown.
data: []u8 = &.{},

/// Compressed blocks prepared during setup for `decompress` mode.
encoded: std.ArrayList(Encoded) = .empty,

/// Exact encoded allocations retained by `store` mode. Null entries have not
/// been reached yet; once full, `stored_next` identifies the oldest block.
stored: []?[]u8 = &.{},
stored_next: usize = 0,

/// Reused by all encoding passes.
compression_output: []u8 = &.{},

/// Private working copy of a dump chunk when shuffling is needed.
compression_input: []u8 = &.{},

/// The cell region shared by all chunks of a page dump.
cells: CompressedPage.CellRegion = .{},

/// Reused by decompression mode. Its length is at least one input chunk.
decompression_output: []u8 = &.{},

/// Fixed 16 KiB scratch table required by the compressor.
table: lz4.HashTable = undefined,

pub const Options = struct {
    /// Set by the shared CLI parser for string option ownership.
    _arena: ?std.heap.ArenaAllocator = null,

    /// Select the operation performed inside the timed benchmark step.
    mode: Mode = .compress,

    /// Repeat the complete corpus this many times per benchmark step. Increase
    /// this when the corpus is too small for stable `hyperfine` measurements.
    loops: u32 = 1,

    /// Number of bytes treated as one independent LZ4 block. Real page dumps
    /// should use the exact backing-memory size of the pages being measured.
    @"page-size": usize = 400 * 1024,

    /// Column capacity of the pages in the dump. Omit for raw LZ4.
    cols: ?u16 = null,

    /// Row capacity, when different from a standard scrollback page.
    rows: ?u16 = null,

    /// Number of exact encoded allocations retained by `store` mode before
    /// the oldest allocation is freed and replaced. The default approximates
    /// a 10 MB scrollback composed of standard 400 KiB terminal pages.
    @"retained-pages": usize = 25,

    /// Pre-generated input corpus. `-` reads stdin, although a regular file is
    /// recommended so identical bytes can be reused across benchmark runs.
    /// When unset, all modes are no-ops.
    data: ?[]const u8 = null,

    pub fn deinit(self: *Options) void {
        if (self._arena) |arena| arena.deinit();
        self.* = undefined;
    }
};

pub const Mode = enum {
    /// Walk page boundaries and establish the benchmark loop overhead.
    noop,

    /// Compress each raw page into a reusable compression-bound buffer.
    compress,

    /// Compress and retain exact-sized encoded blocks in a bounded ring.
    store,

    /// Decompress blocks prepared before the timed region.
    decompress,

    /// Print per-page and aggregate encoded sizes. Not a timing benchmark.
    report,
};

const Encoded = struct {
    /// Exact compressed block bytes.
    bytes: []u8,

    /// Exact output length expected by the raw block decoder.
    raw_len: usize,
};

/// Allocate benchmark state. Input data is intentionally loaded later by
/// `setup` so construction is cheap and follows the other benchmarks.
pub fn create(
    alloc: Allocator,
    opts: Options,
) !*PageCompression {
    const ptr = try alloc.create(PageCompression);
    ptr.* = .{
        .alloc = alloc,
        .opts = opts,
    };
    return ptr;
}

/// Release allocations retained across benchmark steps.
pub fn destroy(self: *PageCompression, alloc: Allocator) void {
    self.clearPreparedData();
    alloc.destroy(self);
}

/// Select one operation for the benchmark harness to time.
pub fn benchmark(self: *PageCompression) Benchmark {
    return .init(self, .{
        .stepFn = switch (self.opts.mode) {
            .noop => stepNoop,
            .compress => stepCompress,
            .store => stepStore,
            .decompress => stepDecompress,
            .report => stepReport,
        },
        .setupFn = setup,
        .teardownFn = teardown,
    });
}

/// Load and partition the input corpus. For decompression mode this also
/// creates the encoded blocks, keeping compression outside the timed region.
fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    assert(self.data.len == 0);
    assert(self.encoded.items.len == 0);

    self.setupData() catch |err| {
        log.warn("failed to prepare page compression benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };
}

fn setupData(self: *PageCompression) !void {
    if (self.opts.loops == 0) return error.InvalidLoops;
    if (self.opts.@"page-size" == 0) return error.InvalidPageSize;
    if (self.opts.mode == .store and self.opts.@"retained-pages" == 0)
        return error.InvalidRetainedPages;

    const data_file = try options.dataFile(self.opts.data) orelse return;
    defer data_file.close(global.io());

    self.data = try compat_file.readToEndAlloc(data_file, self.alloc, max_data_size);
    errdefer self.clearPreparedData();
    if (self.data.len == 0 or self.opts.mode == .noop) return;

    self.cells = try self.cellRegion();
    const largest_page = @min(self.opts.@"page-size", self.data.len);
    self.compression_output = try self.alloc.alloc(u8, switch (self.opts.mode) {
        .noop => unreachable,
        .compress => try lz4.compressBound(largest_page),
        .store, .decompress, .report => try CompressedPage.requiredScratch(largest_page),
    });
    if (self.cells.needsShuffle())
        self.compression_input = try self.alloc.alloc(u8, largest_page);

    if (self.opts.mode == .store) try self.prepareStored();
    if (self.opts.mode == .decompress) try self.prepareEncoded();
}

fn cellRegion(self: *const PageCompression) !CompressedPage.CellRegion {
    const cols = self.opts.cols orelse {
        if (self.opts.rows != null) return error.InvalidCellCapacity;
        return .{};
    };
    if (cols == 0) return error.InvalidCellCapacity;
    const page_size = self.opts.@"page-size";
    if (self.data.len % page_size != 0) return error.IncompletePage;

    const cap: pagepkg.Capacity = if (self.opts.rows) |rows| .{
        .cols = cols,
        .rows = rows,
    } else try pagepkg.std_capacity.adjust(.{ .cols = cols });

    if (cap.rows == 0 or @as(u64, cols) * cap.rows * @sizeOf(pagepkg.Cell) > page_size)
        return error.InvalidCellCapacity;
    const layout = pagepkg.Page.layout(cap);
    if (layout.cells_start + layout.cells_size > page_size)
        return error.InvalidCellCapacity;
    return .{ .start = layout.cells_start, .len = layout.cells_size };
}

fn prepareInput(self: *PageCompression, page: []const u8) []const u8 {
    if (!self.cells.needsShuffle()) return page;
    const input = self.compression_input[0..page.len];
    @memcpy(input, page);
    self.cells.shuffle(input);
    return input;
}

fn encodeStored(self: *PageCompression, page: []const u8) lz4.CompressError!?[]const u8 {
    const required = try CompressedPage.requiredScratch(page.len);
    if (required == 0) return null;
    const input = self.prepareInput(page);
    return CompressedPage.encodeMemory(input, self.compression_output[0..required], &self.table);
}

/// Allocate only the ring metadata for `store` mode. The encoded blocks which
/// populate it are intentionally allocated by the timed benchmark step.
fn prepareStored(self: *PageCompression) !void {
    self.stored = try self.alloc.alloc(?[]u8, self.opts.@"retained-pages");
    @memset(self.stored, null);
    self.stored_next = 0;
}

/// Precompress useful pages and verify a restore of each one before timing.
fn prepareEncoded(self: *PageCompression) !void {
    self.decompression_output = try self.alloc.alloc(
        u8,
        @min(self.opts.@"page-size", self.data.len),
    );

    var it = self.pages();
    while (it.next()) |page| {
        const block = try self.encodeStored(page) orelse continue;
        const output = self.decompression_output[0..page.len];
        try CompressedPage.decodeMemory(block, output, self.cells);
        if (!std.mem.eql(u8, page, output)) return error.RoundTripMismatch;

        try self.encoded.ensureUnusedCapacity(self.alloc, 1);
        self.encoded.appendAssumeCapacity(.{
            .bytes = try self.alloc.dupe(u8, block),
            .raw_len = page.len,
        });
    }
}

/// Release everything created by setup. This is shared by teardown and
/// destroy so errors and direct unit-test use remain leak-free.
fn clearPreparedData(self: *PageCompression) void {
    for (self.encoded.items) |block| self.alloc.free(block.bytes);
    self.encoded.deinit(self.alloc);
    self.encoded = .empty;

    for (self.stored) |block| if (block) |bytes| self.alloc.free(bytes);
    if (self.stored.len > 0) self.alloc.free(self.stored);
    self.stored = &.{};
    self.stored_next = 0;

    self.alloc.free(self.compression_output);
    self.alloc.free(self.compression_input);
    self.compression_output = &.{};
    self.compression_input = &.{};
    self.cells = .{};

    if (self.decompression_output.len > 0)
        self.alloc.free(self.decompression_output);
    self.decompression_output = &.{};

    if (self.data.len > 0) self.alloc.free(self.data);
    self.data = &.{};
}

fn teardown(ptr: *anyopaque) void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    self.clearPreparedData();
}

/// Baseline mode: traverse exactly the same page boundaries as compression
/// without invoking the codec.
fn stepNoop(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        var it = self.pages();
        while (it.next()) |page| std.mem.doNotOptimizeAway(page);
    }
}

/// Compress all pages into one reusable output buffer. Only the returned
/// encoded length is consumed because retaining output pages would measure
/// allocation and ownership rather than codec throughput.
fn stepCompress(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        var it = self.pages();
        while (it.next()) |page| {
            const encoded_len = self.encodeUnbounded(page) catch |err| {
                log.warn("page compression failed err={}", .{err});
                return error.BenchmarkFailed;
            };
            std.mem.doNotOptimizeAway(encoded_len);
        }
    }
}

fn encodeUnbounded(self: *PageCompression, page: []const u8) lz4.CompressError!usize {
    const input = self.prepareInput(page);
    return lz4.compress(input, self.compression_output, &self.table);
}

/// Compress and retain exact encoded allocations in a bounded ring, evicting
/// the oldest allocation when full. Pages that cannot save memory stay raw.
fn stepStore(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    if (self.data.len == 0) return;
    assert(self.stored.len > 0);

    for (0..self.opts.loops) |_| {
        var it = self.pages();
        while (it.next()) |page| {
            const block = self.encodeStored(page) catch |err| {
                log.warn("stored page compression failed err={}", .{err});
                return error.BenchmarkFailed;
            } orelse continue;

            const encoded = self.alloc.dupe(u8, block) catch |err| {
                log.warn("stored page allocation failed err={}", .{err});
                return error.BenchmarkFailed;
            };

            const slot = &self.stored[self.stored_next];
            if (slot.*) |previous| self.alloc.free(previous);
            slot.* = encoded;
            self.stored_next = (self.stored_next + 1) % self.stored.len;
            std.mem.doNotOptimizeAway(encoded);
        }
    }
}

/// Decompress blocks prepared by setup. The output allocation is reused so
/// this measures decoding and restoration of cell order without allocation.
fn stepDecompress(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        for (self.encoded.items) |block| {
            const output = self.decompression_output[0..block.raw_len];
            CompressedPage.decodeMemory(block.bytes, output, self.cells) catch |err| {
                log.warn("page decompression failed err={}", .{err});
                return error.BenchmarkFailed;
            };
            std.mem.doNotOptimizeAway(output);
        }
    }
}

/// Print payload sizes using the same retention decision as store mode.
fn stepReport(ptr: *anyopaque) Benchmark.Error!void {
    const self: *PageCompression = @ptrCast(@alignCast(ptr));
    if (self.data.len == 0) return;

    var page_index: usize = 0;
    var raw_total: usize = 0;
    var retained_total: usize = 0;
    var stored_pages: usize = 0;
    var it = self.pages();
    while (it.next()) |page| : (page_index += 1) {
        const block = self.encodeStored(page) catch |err| {
            log.warn("page compression report failed err={}", .{err});
            return error.BenchmarkFailed;
        };
        const retained = if (block) |encoded| encoded.len else page.len;
        raw_total += page.len;
        retained_total += retained;
        if (block != null) stored_pages += 1;
        std.debug.print(
            "page-compression page={d} raw={d} retained={d} ratio={d:.2}% stored={}\n",
            .{ page_index, page.len, retained, percentage(retained, page.len), block != null },
        );
    }

    std.debug.print(
        "page-compression total pages={d} raw={d} retained={d} ratio={d:.2}% " ++
            "stored={d} layout={s} workspace={d} output_bound={d}\n",
        .{
            page_index,
            raw_total,
            retained_total,
            percentage(retained_total, raw_total),
            stored_pages,
            if (self.cells.needsShuffle()) "planes" else "raw",
            @sizeOf(lz4.HashTable) + self.compression_input.len,
            self.compression_output.len,
        },
    );
}

/// Iterate fixed-size page chunks without allocating an index table.
fn pages(self: *const PageCompression) PageIterator {
    return .{
        .data = self.data,
        .page_size = self.opts.@"page-size",
    };
}

const PageIterator = struct {
    data: []const u8,
    page_size: usize,
    offset: usize = 0,

    fn next(self: *PageIterator) ?[]const u8 {
        if (self.offset >= self.data.len) return null;
        const len = @min(self.page_size, self.data.len - self.offset);
        const end = self.offset + len;
        defer self.offset = end;
        return self.data[self.offset..end];
    }
};

fn percentage(part: usize, whole: usize) f64 {
    if (whole == 0) return 0;
    return @as(f64, @floatFromInt(part)) * 100 /
        @as(f64, @floatFromInt(whole));
}

test PageCompression {
    const testing = std.testing;
    const impl: *PageCompression = try .create(testing.allocator, .{});
    defer impl.destroy(testing.allocator);

    const bench = impl.benchmark();
    _ = try bench.run(.once);
}

test "PageCompression store retains exact encoded allocations" {
    const testing = std.testing;
    const page_size = 1024;
    const impl: *PageCompression = try .create(testing.allocator, .{
        .mode = .store,
        .@"page-size" = page_size,
        .@"retained-pages" = 2,
    });
    defer impl.destroy(testing.allocator);

    impl.data = try testing.allocator.alloc(u8, 3 * page_size);
    @memset(impl.data, 0);
    impl.compression_output = try testing.allocator.alloc(
        u8,
        try CompressedPage.requiredScratch(page_size),
    );
    try impl.prepareStored();

    try stepStore(impl);
    try testing.expectEqual(@as(usize, 1), impl.stored_next);
    for (impl.stored) |block| {
        const encoded = block.?;
        try testing.expect(encoded.len < page_size);

        var decoded: [page_size]u8 = undefined;
        _ = try lz4.decompress(encoded, &decoded);
        try testing.expect(std.mem.allEqual(u8, &decoded, 0));
    }
}

test "PageCompression stores only profitable shuffled pages for restore" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const page_size = 4096;
    const impl = try PageCompression.create(alloc, .{
        .mode = .decompress,
        .@"page-size" = page_size,
        .cols = 23,
        .rows = 17,
    });
    defer impl.destroy(alloc);

    impl.data = try alloc.alloc(u8, 2 * page_size);
    impl.cells = try impl.cellRegion();
    impl.compression_output = try alloc.alloc(u8, try CompressedPage.requiredScratch(page_size));
    impl.compression_input = try alloc.alloc(u8, page_size);

    const raw = impl.data[0..page_size];
    @memset(raw, 0);
    const bytes = @sizeOf(pagepkg.Cell);
    for (0..impl.cells.len / bytes) |i| {
        raw[impl.cells.start + i * bytes] = @truncate(i);
        raw[impl.cells.start + i * bytes + 1] = 0xDE;
    }
    var prng: std.Random.DefaultPrng = .init(0x4C5A_CE11);
    prng.random().bytes(impl.data[page_size..]);

    try impl.prepareEncoded();
    try testing.expectEqual(@as(usize, 1), impl.encoded.items.len);
    try stepDecompress(impl);
    try testing.expectEqualSlices(u8, raw, impl.decompression_output);

    // A raw block decode recovers the plane representation, not cell order.
    _ = try lz4.decompress(impl.encoded.items[0].bytes, impl.decompression_output);
    try testing.expectEqual(@as(u8, 1), impl.decompression_output[impl.cells.start + 1]);
    try testing.expectEqual(@as(u8, 0xDE), impl.decompression_output[impl.cells.start + impl.cells.len / bytes]);
}
