//! A per-slot export target and a surface-wide draw target.
//!
//! Rendering goes to `GL_SRGB8_ALPHA8` for linear blending with
//! `GL_FRAMEBUFFER_SRGB` enabled. Mesa cannot export an sRGB texture
//! as a dma-buf, so we blit the encoded pixels verbatim into a distinct
//! `GL_RGBA8` texture for export.
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");
const egl = gl.egl;
const Dmabuf = @import("../Dmabuf.zig");

const log = std.log.scoped(.opengl);

/// Options for initializing a Target
pub const Options = struct {
    /// Desired width
    width: usize,
    /// Desired height
    height: usize,
};

export_buffer: ColorBuffer,
width: usize,
height: usize,

/// Damage since this particular buffer was last filled, which may precede
/// the latest draw by several frames.
pending_damage: Dmabuf.Damage = .full,
lease: ?*Dmabuf.Lease = null,

pub fn init(opts: Options) !Self {
    return .{
        .export_buffer = try .init(opts, .rgba),
        .width = opts.width,
        .height = opts.height,
    };
}

pub fn deinit(self: *Self) void {
    self.export_buffer.deinit();
    if (self.lease) |lease| lease.release();
}

fn shared(self: *const Self) bool {
    return if (self.lease) |lease| lease.shared() else false;
}

/// The compositor may still hold a buffer after the swap chain wraps.
/// Detach its storage instead of overwriting a supposedly immutable texture.
fn ensureWritable(self: *Self) !void {
    if (!self.shared()) return;
    const buffer = try ColorBuffer.init(.{ .width = self.width, .height = self.height }, .rgba);
    self.export_buffer.deinit();
    self.export_buffer = buffer;
    self.lease.?.release();
    self.lease = null;
    self.pending_damage = .full;
}

pub const DrawTarget = struct {
    buffer: ColorBuffer,
    width: usize,
    height: usize,
    contents_valid: bool = false,

    pub fn init(opts: Options) !DrawTarget {
        return .{
            .buffer = try .init(opts, .srgba),
            .width = opts.width,
            .height = opts.height,
        };
    }

    pub fn deinit(self: *DrawTarget) void {
        self.buffer.deinit();
    }

    pub fn framebuffer(self: *const DrawTarget) gl.Framebuffer {
        return self.buffer.framebuffer;
    }
};

const ColorBuffer = struct {
    framebuffer: gl.Framebuffer,
    texture: gl.Texture,

    fn init(opts: Options, format: gl.Texture.InternalFormat) !ColorBuffer {
        const texture = try gl.Texture.create();
        errdefer texture.destroy();
        {
            const bound_tex = try texture.bind(.@"2d");
            defer bound_tex.unbind();
            try bound_tex.parameter(.min_filter, .nearest);
            try bound_tex.parameter(.mag_filter, .nearest);
            try bound_tex.parameter(.wrap_s, .clamp_to_edge);
            try bound_tex.parameter(.wrap_t, .clamp_to_edge);
            try bound_tex.image2D(
                0,
                format,
                @intCast(opts.width),
                @intCast(opts.height),
                .rgba,
                .unsigned_byte,
                null,
            );
            try bound_tex.parameter(.base_level, 0);
            try bound_tex.parameter(.max_level, 0);
        }

        const fbo = try gl.Framebuffer.create();
        errdefer fbo.destroy();
        {
            const bound_fbo = try fbo.bind(.framebuffer);
            defer bound_fbo.unbind();
            try bound_fbo.texture2D(.color0, .@"2d", texture, 0);
            switch (bound_fbo.checkStatus()) {
                .complete => {},
                else => |status| {
                    log.warn("color framebuffer incomplete format={t} status={}", .{ format, status });
                    return error.FramebufferIncomplete;
                },
            }
        }

        return .{ .framebuffer = fbo, .texture = texture };
    }

    fn deinit(self: *ColorBuffer) void {
        self.framebuffer.destroy();
        self.texture.destroy();
    }
};

pub fn exportDmabuf(
    self: *Self,
    alloc: Allocator,
    display: *egl.Display,
    context: *egl.Context,
    draw_framebuffer: gl.Framebuffer,
) !Dmabuf {
    try self.ensureWritable();
    try self.blitToExport(draw_framebuffer, self.pending_damage);

    const image: *egl.Image = try .create(
        display,
        context,
        .{ .texture_2d = self.export_buffer.texture.id },
        &.{},
    );
    defer image.destroy(display) catch {};

    const query = try image.exportDmabufQuery(display);

    if (query.num_planes < 1 or query.num_planes > Dmabuf.max_planes) {
        log.err("DMABUF has too many planes={}", .{query.num_planes});
        return error.DmabufTooManyPlanes;
    }

    var planes: Dmabuf.Planes = .{ .count = @intCast(query.num_planes) };
    try image.exportDmabuf(
        display,
        &planes.fds,
        &planes.strides,
        &planes.offsets,
    );
    try planes.validate();
    errdefer planes.deinit();

    if (self.lease == null) {
        const lease = try alloc.create(Dmabuf.Lease);
        lease.* = .{ .alloc = alloc };
        self.lease = lease;
    }
    self.lease.?.retain();
    planes.lease = self.lease;
    self.pending_damage = .none;

    return .{
        .width = @intCast(self.width),
        .height = @intCast(self.height),
        // bitCast instead of intCast since the numerical value of fourccs
        // is rather meaningless, and we only care about the bit pattern
        .fourcc = @bitCast(query.fourcc),
        .modifier = query.modifier,
        .premultiplied = true,
        .planes = planes,
    };
}

/// Copy the rendered frame into the export framebuffer, flipped vertically.
///
/// OpenGL stores the bottom row first, but consumers of the frame expect
/// the top row first. Swapping the destination Y bounds of the blit flips
/// the image as part of the copy.
fn blitToExport(self: *const Self, draw_framebuffer: gl.Framebuffer, damage: Dmabuf.Damage) !void {
    const height: u32 = @intCast(self.height);
    const band: Dmabuf.Band = switch (damage) {
        .none => return,
        .full => .{ .start = 0, .end = height },
        .band => |band| band,
    };
    const src = band.flipped(height);

    // Disable conversion so the blit copies the stored sRGB values verbatim.
    try gl.disable(gl.c.GL_FRAMEBUFFER_SRGB);
    defer gl.enable(gl.c.GL_FRAMEBUFFER_SRGB) catch |err| {
        log.err("Error re-enabling GL_FRAMEBUFFER_SRGB, err={}", .{err});
    };

    const read_bind = try draw_framebuffer.bind(.read);
    defer read_bind.unbind();

    const draw_bind = try self.export_buffer.framebuffer.bind(.draw);
    defer draw_bind.unbind();

    try gl.blitFramebuffer(
        0,
        @intCast(src.start),
        @intCast(self.width),
        @intCast(src.end),
        0,
        @intCast(band.end),
        @intCast(self.width),
        @intCast(band.start),
        .{ .color_buffer_bit = true },
        .nearest,
    );
}

/// Read the current contents of the framebuffer into CPU memory.
///
/// This is used by the CPU readback presentation fallback. The
/// returned data is tightly-packed RGBA8 with premultiplied alpha,
/// i.e. `width * 4` bytes per row, containing sRGB-encoded values:
/// `GL_FRAMEBUFFER_SRGB` has no effect on `ReadPixels`, so the stored
/// values are returned verbatim.
pub fn readPixelsAlloc(
    self: *Self,
    alloc: Allocator,
    draw_framebuffer: gl.Framebuffer,
) ![]u8 {
    self.pending_damage = .full;
    const flip_succeeded = !self.shared() and if (self.blitToExport(draw_framebuffer, .full)) |_| true else |err| blk: {
        log.warn("export blit failed, flipping on the CPU err={}", .{err});
        break :blk false;
    };

    const fb = if (flip_succeeded) self.export_buffer.framebuffer else draw_framebuffer;
    const bind = try fb.bind(.read);
    defer bind.unbind();

    const pixels = try alloc.alloc(u8, self.width * self.height * 4);
    errdefer alloc.free(pixels);

    try gl.readPixels(
        0,
        0,
        @intCast(self.width),
        @intCast(self.height),
        .rgba,
        .unsigned_byte,
        pixels.ptr,
    );

    if (!flip_succeeded) {
        const stride = self.width * 4;
        for (0..self.height / 2) |y| {
            const top = pixels[y * stride ..][0..stride];
            const bottom = pixels[(self.height - 1 - y) * stride ..][0..stride];
            for (top, bottom) |*a, *b| std.mem.swap(u8, a, b);
        }
    }

    return pixels;
}
