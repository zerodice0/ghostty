//! Wrapper for handling render passes.
const Self = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const gl = @import("opengl");

const Sampler = @import("Sampler.zig");
const Target = @import("Target.zig");
const Texture = @import("Texture.zig");
const Pipeline = @import("Pipeline.zig");
const Buffer = @import("buffer.zig").Buffer;
const Band = @import("../Dmabuf.zig").Band;

/// Options for beginning a render pass.
pub const Options = struct {
    /// Color attachments for this render pass.
    attachments: []const Attachment,
    draw_framebuffer: gl.Framebuffer,
    failed: *bool,
    scissor: ?struct { band: Band, width: usize } = null,

    /// Describes a color attachment.
    pub const Attachment = struct {
        target: union(enum) {
            texture: Texture,
            target: Target,
        },
        clear_color: ?[4]f32 = null,
    };
};

/// Describes a step in a render pass.
pub const Step = struct {
    pipeline: Pipeline,
    uniforms: ?gl.Buffer = null,
    buffers: []const ?gl.Buffer = &.{},
    textures: []const ?Texture = &.{},
    samplers: []const ?Sampler = &.{},
    draw: Draw,

    /// Describes the draw call for this step.
    pub const Draw = struct {
        type: gl.Primitive,
        vertex_count: usize,
        instance_count: usize = 1,
    };
};

attachments: []const Options.Attachment,
draw_framebuffer: gl.Framebuffer,
failed: *bool,
scissored: bool,

step_number: usize = 0,

/// Begin a render pass.
pub fn begin(
    opts: Options,
) Self {
    if (opts.scissor) |scissor| {
        gl.glad.context.Scissor.?(0, @intCast(scissor.band.start), @intCast(scissor.width), @intCast(scissor.band.height()));
        gl.enable(gl.c.GL_SCISSOR_TEST) catch {
            opts.failed.* = true;
        };
    }
    return .{
        .attachments = opts.attachments,
        .draw_framebuffer = opts.draw_framebuffer,
        .failed = opts.failed,
        .scissored = opts.scissor != null,
    };
}

/// Add a step to this render pass.
pub fn step(self: *Self, s: Step) void {
    if (s.draw.instance_count == 0 or self.failed.*) return;
    self.draw(s) catch {
        self.failed.* = true;
    };
}

fn draw(self: *Self, s: Step) !void {
    const pbind = try s.pipeline.program.use();
    defer pbind.unbind();

    const vaobind = try s.pipeline.vao.bind();
    defer vaobind.unbind();

    const fbobind = switch (self.attachments[0].target) {
        .target => try self.draw_framebuffer.bind(.framebuffer),
        .texture => |t| bind: {
            const fbobind = try s.pipeline.fbo.bind(.framebuffer);
            errdefer fbobind.unbind();
            try fbobind.texture2D(.color0, t.target, t.texture, 0);
            break :bind fbobind;
        },
    };
    defer fbobind.unbind();

    defer self.step_number += 1;

    // If we have a clear color and this is the
    // first step in the pass, go ahead and clear.
    if (self.step_number == 0) if (self.attachments[0].clear_color) |c| {
        gl.clearColor(c[0], c[1], c[2], c[3]);
        gl.clear(gl.c.GL_COLOR_BUFFER_BIT);
    };

    // Bind the uniform buffer we bind at index 1 to align with Metal.
    if (s.uniforms) |ubo| {
        _ = try ubo.bindBase(.uniform, 1);
    }

    // Bind relevant texture units.
    for (s.textures, 0..) |t, i| if (t) |tex| {
        try gl.Texture.active(@intCast(i));
        _ = try tex.texture.bind(tex.target);
    };

    // Bind relevant samplers.
    for (s.samplers, 0..) |s_, i| if (s_) |sampler| {
        _ = try sampler.sampler.bind(@intCast(i));
    };

    // Bind 0th buffer as the vertex buffer,
    // and bind the rest as storage buffers.
    if (s.buffers.len > 0) {
        if (s.buffers[0]) |vbo| try vaobind.bindVertexBuffer(
            0,
            vbo.id,
            0,
            @intCast(s.pipeline.stride),
        );

        for (s.buffers[1..], 1..) |b, i| if (b) |buf| {
            _ = try buf.bindBase(.storage, @intCast(i));
        };
    }

    if (s.pipeline.blending_enabled) {
        try gl.enable(gl.c.GL_BLEND);
        try gl.blendFunc(gl.c.GL_ONE, gl.c.GL_ONE_MINUS_SRC_ALPHA);
    } else {
        try gl.disable(gl.c.GL_BLEND);
    }

    try gl.drawArraysInstanced(
        s.draw.type,
        0,
        @intCast(s.draw.vertex_count),
        @intCast(s.draw.instance_count),
    );
}

/// Complete this render pass.
/// This struct can no longer be used after calling this.
pub fn complete(self: *const Self) void {
    // Blits must not inherit the scissor from the draw pass.
    if (self.scissored) gl.disable(gl.c.GL_SCISSOR_TEST) catch {
        self.failed.* = true;
    };
    gl.flush();
}
