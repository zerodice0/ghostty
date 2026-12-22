//! Benchmarks loading a main Ghostty config and its `--files` included
//! configs. Setup generates small files in a private temporary directory;
//! teardown removes the directory. Each of `--loops` timed iterations starts
//! with built-in defaults and loads, finalizes, and frees a fresh config.
//! The user's default files and CLI config overrides are not loaded.
//!
//! ## Example
//!
//!     ghostty-bench +config-load --files=256 --loops=100
const ConfigLoad = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Config = @import("../config.zig").Config;
const TempDir = @import("../os/main.zig").TempDir;
const os_file = @import("../os/file.zig");
const global = @import("../global.zig");
const Benchmark = @import("Benchmark.zig");

const log = std.log.scoped(.@"config-load-bench");
const main_name = "config.ghostty";

alloc: Allocator,
opts: Options,
temp_dir: ?TempDir = null,
path_buf: [Dir.max_path_bytes]u8 = undefined,
path_len: usize = 0,

pub const Options = struct {
    files: u32 = 64,
    loops: u32 = 100,
};

pub fn create(alloc: Allocator, opts: Options) !*ConfigLoad {
    if (opts.loops == 0) return error.InvalidValue;
    const ptr = try alloc.create(ConfigLoad);
    ptr.* = .{ .alloc = alloc, .opts = opts };
    return ptr;
}

pub fn destroy(self: *ConfigLoad, alloc: Allocator) void {
    alloc.destroy(self);
}

pub fn benchmark(self: *ConfigLoad) Benchmark {
    return .init(self, .{
        .setupFn = setup,
        .stepFn = step,
        .teardownFn = teardown,
    });
}

fn setup(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ConfigLoad = @ptrCast(@alignCast(ptr));
    self.prepare() catch |err| {
        log.warn("failed to prepare config load benchmark err={}", .{err});
        return error.BenchmarkFailed;
    };
}

fn privateTempDir() !TempDir {
    const io = global.io();
    const path = try os_file.allocTmpDir(std.heap.page_allocator, global.environ());
    defer os_file.freeTmpDir(std.heap.page_allocator, path);
    const parent = try Dir.cwd().openDir(io, path, .{});
    errdefer parent.close(io);

    const permissions: Dir.Permissions = if (comptime @hasDecl(Dir.Permissions, "fromMode"))
        .fromMode(0o700)
    else
        .default_dir;
    while (true) {
        var name_buf: [os_file.random_basename_len:0]u8 = undefined;
        const name = try os_file.randomBasename(&name_buf);
        name_buf[name.len] = 0;
        parent.createDir(io, name, permissions) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer parent.deleteDir(io, name) catch {};
        return .{
            .dir = try parent.openDir(io, name, .{ .follow_symlinks = false }),
            .parent = parent,
            .name_buf = name_buf,
        };
    }
}

fn prepare(self: *ConfigLoad) !void {
    const io = global.io();
    var td = try privateTempDir();
    errdefer td.deinit();
    const file = try td.dir.createFile(io, main_name, .{ .exclusive = true });
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = file.writer(io, &buf);
    try writer.interface.writeAll(
        \\command = ghostty-bench
        \\working-directory = inherit
        \\click-repeat-interval = 500
        \\
    );

    for (0..self.opts.files) |i| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "fragment-{d}.ghostty", .{i});
        var data_buf: [128]u8 = undefined;
        const data = try std.fmt.bufPrint(
            &data_buf,
            "font-size = {d}\ncursor-style = bar\nwindow-padding-x = 8\n",
            .{13 + i % 8},
        );
        try td.dir.writeFile(io, .{
            .sub_path = name,
            .data = data,
            .flags = .{ .exclusive = true },
        });
        try writer.interface.print("config-file = {s}\n", .{name});
    }
    try writer.end();
    self.path_len = try td.dir.realPathFile(io, main_name, &self.path_buf);
    self.temp_dir = td;
}

fn teardown(ptr: *anyopaque) void {
    const self: *ConfigLoad = @ptrCast(@alignCast(ptr));
    self.temp_dir.?.deinit();
    self.temp_dir = null;
}

fn load(self: *ConfigLoad) !Config {
    var config = try Config.default(self.alloc);
    errdefer config.deinit();
    try config.loadFile(self.alloc, self.path_buf[0..self.path_len]);
    try config.loadRecursiveFiles(self.alloc);
    try config.finalize();
    if (!config._diagnostics.empty()) {
        log.warn("config fixture generated a diagnostic: {s}", .{config._diagnostics.items()[0].message});
        return error.InvalidFixture;
    }
    return config;
}

fn step(ptr: *anyopaque) Benchmark.Error!void {
    const self: *ConfigLoad = @ptrCast(@alignCast(ptr));
    for (0..self.opts.loops) |_| {
        var config = self.load() catch |err| {
            log.warn("failed to load config benchmark fixture err={}", .{err});
            return error.BenchmarkFailed;
        };
        config.deinit();
    }
}

test "ConfigLoad benchmark removes its fixture" {
    const testing = std.testing;
    const impl = try create(testing.allocator, .{ .files = 3, .loops = 1 });
    defer impl.destroy(testing.allocator);
    _ = try impl.benchmark().run(.once);

    const dir = std.fs.path.dirname(impl.path_buf[0..impl.path_len]).?;
    if (Dir.openDirAbsolute(testing.io, dir, .{})) |handle| {
        handle.close(testing.io);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(error.FileNotFound, err);
}

test "ConfigLoad loads relative includes in order" {
    const testing = std.testing;
    const impl = try create(testing.allocator, .{ .files = 3 });
    defer impl.destroy(testing.allocator);
    try impl.prepare();
    defer teardown(impl);

    var config = try impl.load();
    defer config.deinit();
    try testing.expectEqual(@as(f32, 15), config.@"font-size");
}
