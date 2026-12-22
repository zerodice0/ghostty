const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc");
const macos = @import("macos");

const mtl = @import("api.zig");
const Metal = @import("../Metal.zig");

const log = std.log.scoped(.metal);

/// Options for initializing a buffer.
pub const Options = struct {
    /// MTLDevice
    device: objc.Object,
    resource_options: mtl.MTLResourceOptions,
};

/// Metal data storage for a certain set of equal types. This is usually
/// used for vertex buffers, etc. This helpful wrapper makes it easy to
/// prealloc, shrink, grow, sync, buffers with Metal.
pub fn Buffer(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The options this buffer was initialized with.
        opts: Options,

        /// The underlying MTLBuffer object.
        buffer: objc.Object,

        /// The allocated length of the buffer.
        /// Note that this is the number
        /// of `T`s not the size in bytes.
        len: usize,

        /// Initialize a buffer with the given length pre-allocated.
        pub fn init(opts: Options, len: usize) !Self {
            const id = opts.device.msgSend(
                ?*anyopaque,
                objc.sel("newBufferWithLength:options:"),
                .{
                    @as(c_ulong, @intCast(len * @sizeOf(T))),
                    opts.resource_options,
                },
            ) orelse return error.MetalFailed;

            return .{ .buffer = objc.Object.fromId(id), .opts = opts, .len = len };
        }

        /// Init the buffer filled with the given data.
        pub fn initFill(opts: Options, data: []const T) !Self {
            const id = opts.device.msgSend(
                ?*anyopaque,
                objc.sel("newBufferWithBytes:length:options:"),
                .{
                    @as(*const anyopaque, @ptrCast(data.ptr)),
                    @as(c_ulong, @intCast(data.len * @sizeOf(T))),
                    opts.resource_options,
                },
            ) orelse return error.MetalFailed;

            return .{ .buffer = objc.Object.fromId(id), .opts = opts, .len = data.len };
        }

        pub fn deinit(self: *const Self) void {
            self.buffer.msgSend(void, objc.sel("release"), .{});
        }

        /// Sync new contents to the buffer. The data is expected to be the
        /// complete contents of the buffer. If the amount of data is larger
        /// than the buffer length, the buffer will be reallocated.
        ///
        /// If the amount of data is smaller than the buffer length, the
        /// remaining data in the buffer is left untouched.
        pub fn sync(self: *Self, data: []const T) !void {
            try self.syncRange(data, 0, data.len);
        }

        /// A change that grows the buffer must supply the complete contents.
        pub fn syncRange(self: *Self, data: []const T, offset: usize, total_len: usize) !void {
            if (data.len == 0) return;
            if (total_len > self.len) {
                std.debug.assert(offset == 0 and data.len == total_len);
                try self.grow(total_len);
            }

            const dst = try self.contents();
            const src = std.mem.sliceAsBytes(data);
            const byte_offset = offset * @sizeOf(T);
            @memcpy(dst[byte_offset..][0..src.len], src);
            self.didModify(byte_offset, src.len);
        }

        /// Sync a range in the packed lists, or all lists if the buffer grows.
        pub fn syncFromArrayLists(
            self: *Self,
            lists: []const std.ArrayList(T),
            start: usize,
            end: usize,
            offset: usize,
            total_len: usize,
        ) !void {
            if (total_len == 0) return;
            const needs_growth = total_len > self.len;
            if (!needs_growth and start == end) return;

            if (needs_growth) try self.grow(total_len);

            const dst = try self.contents();
            const byte_start = if (needs_growth) 0 else offset * @sizeOf(T);
            var byte_offset = byte_start;
            for (if (needs_growth) lists else lists[start..end]) |list| {
                if (list.items.len == 0) continue;
                const src = std.mem.sliceAsBytes(list.items);
                @memcpy(dst[byte_offset..][0..src.len], src);
                byte_offset += src.len;
            }
            if (byte_offset != byte_start) self.didModify(byte_start, byte_offset - byte_start);
        }

        fn grow(self: *Self, total_len: usize) !void {
            const new = try init(self.opts, total_len * 2);
            self.deinit();
            self.* = new;
        }

        fn contents(self: *const Self) ![*]u8 {
            return self.buffer.msgSend(?[*]u8, objc.sel("contents"), .{}) orelse {
                log.warn("buffer contents ptr is null", .{});
                return error.MetalFailed;
            };
        }

        fn didModify(self: *const Self, offset: usize, len: usize) void {
            if (self.opts.resource_options.storage_mode != .managed) return;
            self.buffer.msgSend(
                void,
                "didModifyRange:",
                .{macos.foundation.Range.init(offset, len)},
            );
        }
    };
}
