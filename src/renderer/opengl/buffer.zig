const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");

const OpenGL = @import("../OpenGL.zig");

const log = std.log.scoped(.opengl);

/// Options for initializing a buffer.
pub const Options = struct {
    target: gl.Buffer.Target = .array,
    usage: gl.Buffer.Usage = .dynamic_draw,
};

/// OpenGL data storage for a certain set of equal types. This is usually
/// used for vertex buffers, etc. This helpful wrapper makes it easy to
/// prealloc, shrink, grow, sync, buffers with OpenGL.
pub fn Buffer(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Underlying `gl.Buffer` instance.
        buffer: gl.Buffer,

        /// Options this buffer was allocated with.
        opts: Options,

        /// Current allocated length of the data store.
        /// Note this is the number of `T`s, not the size in bytes.
        len: usize,

        /// Initialize a buffer with the given length pre-allocated.
        pub fn init(opts: Options, len: usize) !Self {
            const buffer = try gl.Buffer.create();
            errdefer buffer.destroy();

            const binding = try buffer.bind(opts.target);
            defer binding.unbind();

            try binding.setDataNullManual(len * @sizeOf(T), opts.usage);

            return .{
                .buffer = buffer,
                .opts = opts,
                .len = len,
            };
        }

        /// Init the buffer filled with the given data.
        pub fn initFill(opts: Options, data: []const T) !Self {
            const buffer = try gl.Buffer.create();
            errdefer buffer.destroy();

            const binding = try buffer.bind(opts.target);
            defer binding.unbind();

            try binding.setData(data, opts.usage);

            return .{
                .buffer = buffer,
                .opts = opts,
                .len = data.len,
            };
        }

        pub fn deinit(self: Self) void {
            self.buffer.destroy();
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
            const binding = try self.buffer.bind(self.opts.target);
            defer binding.unbind();

            if (total_len > self.len) {
                std.debug.assert(offset == 0 and data.len == total_len);
                try self.grow(binding, total_len);
            }

            try binding.setSubData(offset * @sizeOf(T), data);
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

            const binding = try self.buffer.bind(self.opts.target);
            defer binding.unbind();

            if (needs_growth) try self.grow(binding, total_len);

            var byte_offset = if (needs_growth) 0 else offset * @sizeOf(T);
            for (if (needs_growth) lists else lists[start..end]) |list| {
                if (list.items.len == 0) continue;
                try binding.setSubData(byte_offset, list.items);
                byte_offset += list.items.len * @sizeOf(T);
            }
        }

        fn grow(self: *Self, binding: gl.Buffer.Binding, total_len: usize) !void {
            const len = total_len * 2;
            try binding.setDataNullManual(len * @sizeOf(T), self.opts.usage);
            self.len = len;
        }
    };
}
