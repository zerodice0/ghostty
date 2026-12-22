//! Wrapper for handling textures.
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");

const OpenGL = @import("../OpenGL.zig");

const log = std.log.scoped(.opengl);

/// Options for initializing a texture.
pub const Options = struct {
    format: gl.Texture.Format,
    internal_format: gl.Texture.InternalFormat,
    target: gl.Texture.Target,
    min_filter: gl.Texture.MinFilter,
    mag_filter: gl.Texture.MagFilter,
    wrap_s: gl.Texture.Wrap,
    wrap_t: gl.Texture.Wrap,
};

texture: gl.Texture,

/// The width of this texture.
width: usize,
/// The height of this texture.
height: usize,

/// Format for this texture.
format: gl.Texture.Format,

/// Target for this texture.
target: gl.Texture.Target,

pub const Error = error{
    /// An OpenGL API call failed.
    OpenGLFailed,
};

/// Initialize a texture
pub fn init(
    opts: Options,
    width: usize,
    height: usize,
    data: ?[]const u8,
) Error!Self {
    const tex = gl.Texture.create() catch return error.OpenGLFailed;
    errdefer tex.destroy();
    {
        const texbind = tex.bind(opts.target) catch return error.OpenGLFailed;
        defer texbind.unbind();
        texbind.parameter(.wrap_s, opts.wrap_s) catch return error.OpenGLFailed;
        texbind.parameter(.wrap_t, opts.wrap_t) catch return error.OpenGLFailed;
        texbind.parameter(.min_filter, opts.min_filter) catch return error.OpenGLFailed;
        texbind.parameter(.mag_filter, opts.mag_filter) catch return error.OpenGLFailed;
        texbind.image2D(
            0,
            opts.internal_format,
            @intCast(width),
            @intCast(height),
            opts.format,
            .unsigned_byte,
            if (data) |d| @ptrCast(d.ptr) else null,
        ) catch return error.OpenGLFailed;
    }

    return .{
        .texture = tex,
        .width = width,
        .height = height,
        .format = opts.format,
        .target = opts.target,
    };
}

pub fn deinit(self: Self) void {
    self.texture.destroy();
}

/// Replace a region of the texture with the provided data.
///
/// Does NOT check the dimensions of the data to ensure correctness.
pub fn replaceRegion(
    self: Self,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    data: []const u8,
) Error!void {
    const texbind = self.texture.bind(self.target) catch return error.OpenGLFailed;
    defer texbind.unbind();
    try self.replaceBoundRegion(texbind, x, y, width, height, data);
}

/// Replace a region using tightly arranged pixels and a source row stride
/// specified in pixels, not bytes.
pub fn replaceRegionStrided(
    self: Self,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    row_length: usize,
    data: []const u8,
) Error!void {
    const texbind = self.texture.bind(self.target) catch return error.OpenGLFailed;
    defer texbind.unbind();

    const row_pixels: gl.c.GLint = if (row_length == width) 0 else @intCast(row_length);
    var old_row_length: gl.c.GLint = 0;
    var old_alignment: gl.c.GLint = 4;
    gl.glad.context.GetIntegerv.?(gl.c.GL_UNPACK_ROW_LENGTH, &old_row_length);
    gl.glad.context.GetIntegerv.?(gl.c.GL_UNPACK_ALIGNMENT, &old_alignment);
    const change_alignment = row_length % @as(usize, @intCast(old_alignment)) != 0;

    defer if (old_row_length != row_pixels) {
        gl.glad.context.PixelStorei.?(gl.c.GL_UNPACK_ROW_LENGTH, old_row_length);
    };
    defer if (change_alignment) {
        gl.glad.context.PixelStorei.?(gl.c.GL_UNPACK_ALIGNMENT, old_alignment);
    };
    if (old_row_length != row_pixels) {
        gl.glad.context.PixelStorei.?(gl.c.GL_UNPACK_ROW_LENGTH, row_pixels);
    }
    if (change_alignment) {
        gl.glad.context.PixelStorei.?(gl.c.GL_UNPACK_ALIGNMENT, 1);
    }

    try self.replaceBoundRegion(texbind, x, y, width, height, data);
}

fn replaceBoundRegion(
    self: Self,
    texbind: gl.Texture.Binding,
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    data: []const u8,
) Error!void {
    texbind.subImage2D(
        0,
        @intCast(x),
        @intCast(y),
        @intCast(width),
        @intCast(height),
        self.format,
        .unsigned_byte,
        data.ptr,
    ) catch return error.OpenGLFailed;
}
