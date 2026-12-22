//! Kitty graphics protocol animation support.
//!
//! https://sw.kovidgoyal.net/kitty/graphics-protocol/#animation
//!
//! An animation is a set of frames attached to an existing image.
//! Frame 1 (the "root frame") is the image's own base data. Frames
//! 2..N are stored here. Unlike Kitty, which stores frames as delta
//! rectangles in a disk cache and composes them lazily, we compose
//! every frame eagerly into a full image-sized RGBA buffer at load
//! time. This trades some memory for a much simpler model: a frame is
//! always ready to display and there are no reference chains to
//! maintain, coalesce, or garbage collect. Frame storage is bounded
//! by the same byte limit as image storage.
//!
//! To keep composition to a single pixel format, an image is
//! converted to RGBA the first time an animation command composes
//! into it, and all transmitted frame data is converted to RGBA
//! before composition. Blending an opaque (alpha=255) source pixel
//! degenerates to a copy, so this loses no information relative to
//! Kitty's separate RGB/RGBA paths. The pixel-level primitives
//! (conversion, fill, rectangle composition) live in
//! graphics_pixel.zig.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The gap assigned to a newly created frame when the command doesn't
/// specify one (z omitted or z=0). Taken from Kitty (DEFAULT_GAP).
pub const default_gap_ms: u32 = 40;

/// Animation state for a single image. Heap-allocated and owned by
/// the Image. This is created lazily by the first animation command that
/// needs it.
pub const Animation = struct {
    /// The frames following the root frame: `frames.items[i]` is
    /// protocol frame number `i + 2`. The root frame (frame 1) is the
    /// image's base data and is not stored here.
    frames: std.ArrayList(Frame) = .empty,

    /// Aggregates for `frames`, excluding the root frame.
    pending_frames: usize = 0,
    frame_gap_ms: u64 = 0,
    frame_bytes: usize = 0,

    /// The index of this image in its storage's active animation list.
    active_index: ?usize = null,

    /// The gap of the root frame in milliseconds. Zero means gapless:
    /// the frame is skipped during playback. Kitty creates the root
    /// frame with a zero gap; the client gives it one with a=a,r=1,z=N.
    root_gap_ms: u32 = 0,

    /// The zero-based index of the frame currently displayed: 0 is
    /// the root frame, i >= 1 is frames.items[i - 1].
    current_index: u32 = 0,

    /// Playback state. Every image starts stopped (client-driven).
    state: State = .stopped,

    /// Maximum number of loops to play (0 = infinite). Set from the
    /// a=a v key as v-1, per the protocol's off-by-one encoding.
    max_loops: u32 = 0,

    /// Number of completed loops since playback started.
    current_loop: u32 = 0,

    /// Timestamp in milliseconds (on the ticker's clock, see
    /// ImageStorage.animationTick) when the current frame was shown.
    /// Null means "not yet shown"; the next tick stamps it.
    frame_shown_at_ms: ?u64 = null,

    pub const State = enum {
        /// Not advancing; frames change only via a=a c=N (client-driven).
        stopped,
        /// Advancing, but playback parks on the last frame waiting
        /// for more frames instead of looping (a=a s=2).
        loading,
        /// Advancing and looping (a=a s=3).
        running,
    };

    /// One frame after the root frame.
    ///
    /// A frame is normally complete: `data` holds its pixels. A frame can
    /// also be pending, which means it exists and has its place in the
    /// animation, but its pixels have not arrived yet. This happens when
    /// a terminal is restored from a snapshot, where the frame list
    /// arrives first and the pixels follow later. A pending frame keeps
    /// its full size reserved against the storage limit, so the pixels
    /// always fit when they arrive.
    ///
    /// ```zig
    /// // A pending frame for a 2x2 image: 2 * 2 * 4 bytes of RGBA.
    /// const frame: Frame = .{ .data = &.{}, .gap_ms = 40, .pending_len = 16 };
    /// frame.isPending(); // true
    /// frame.storageSize(); // 16
    /// ```
    ///
    /// Use `ImageStorage.PendingImage.completeFrame` to attach the pixels
    /// to a pending frame.
    pub const Frame = struct {
        /// Fully composed pixel data, always image width * height * 4
        /// bytes of RGBA. Empty while the frame is pending.
        data: []u8,

        /// Milliseconds this frame is displayed before advancing.
        /// Zero means gapless: skipped during playback.
        gap_ms: u32,

        /// The byte length of the pixels this frame is waiting for, or
        /// zero if the frame is complete. Always image width * height * 4
        /// for a pending frame.
        pending_len: usize = 0,

        /// Returns true if this frame's pixels have not arrived yet.
        pub fn isPending(self: Frame) bool {
            return self.pending_len > 0;
        }

        /// Bytes of pixel data this frame holds, or will hold once its
        /// pixels arrive. This is what the frame counts against the
        /// storage limit.
        pub fn storageSize(self: Frame) usize {
            return if (self.isPending()) self.pending_len else self.data.len;
        }
    };

    pub fn deinit(self: *Animation, alloc: Allocator) void {
        for (self.frames.items) |frame| alloc.free(frame.data);
        self.frames.deinit(alloc);
    }

    pub fn appendFrame(self: *Animation, alloc: Allocator, frame: Frame) Allocator.Error!void {
        const bytes = std.math.add(usize, self.frame_bytes, frame.storageSize()) catch
            return error.OutOfMemory;
        try self.frames.append(alloc, frame);
        self.pending_frames += @intFromBool(frame.isPending());
        self.frame_gap_ms += frame.gap_ms;
        self.frame_bytes = bytes;
    }

    pub fn removeFrame(self: *Animation, index: usize) Frame {
        const frame = self.frames.orderedRemove(index);
        self.pending_frames -= @intFromBool(frame.isPending());
        self.frame_gap_ms -= frame.gap_ms;
        self.frame_bytes -= frame.storageSize();
        return frame;
    }

    /// Attach pixels to an existing pending frame without changing its size.
    pub fn completeFrame(self: *Animation, index: usize, data: []u8) bool {
        const frame = &self.frames.items[index];
        if (!frame.isPending() or frame.pending_len != data.len) return false;
        frame.* = .{ .data = data, .gap_ms = frame.gap_ms };
        self.pending_frames -= 1;
        return true;
    }

    /// The total number of frames including the root frame.
    pub fn frameCount(self: *const Animation) u32 {
        return @intCast(self.frames.items.len + 1);
    }

    /// The gap of the frame at the given zero-based index.
    pub fn gapAt(self: *const Animation, index: u32) u32 {
        if (index == 0) return self.root_gap_ms;
        return self.frames.items[index - 1].gap_ms;
    }

    /// Set the gap of the frame at the given zero-based index.
    pub fn setGapAt(self: *Animation, index: u32, gap_ms: u32) void {
        if (index == 0) {
            self.root_gap_ms = gap_ms;
        } else {
            const frame = &self.frames.items[index - 1];
            self.frame_gap_ms = self.frame_gap_ms - frame.gap_ms + gap_ms;
            frame.gap_ms = gap_ms;
        }
    }

    /// The sum of all frame gaps. An animation with a zero duration
    /// (every frame gapless) never advances; this doubles as the
    /// guard that keeps the gapless-skip loop in animationTick from
    /// spinning forever, exactly like Kitty's animation_duration.
    pub fn durationMs(self: *const Animation) u64 {
        return self.root_gap_ms + self.frame_gap_ms;
    }

    /// Bytes of frame data held by this animation, counted against
    /// the image storage limit. Pending frames count at their full size.
    pub fn frameBytes(self: *const Animation) usize {
        return self.frame_bytes;
    }

    /// Returns true if any frame's pixels have not arrived yet. An
    /// animation with pending frames does not play until they all
    /// arrive, the same as an image whose own pixels are pending.
    pub fn hasPendingFrames(self: *const Animation) bool {
        return self.pending_frames != 0;
    }
};

test "animation gap helpers" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var anim: Animation = .{};
    defer anim.deinit(alloc);
    try anim.appendFrame(alloc, .{
        .data = try alloc.alloc(u8, 4),
        .gap_ms = 100,
    });

    try testing.expectEqual(@as(u32, 2), anim.frameCount());
    try testing.expectEqual(@as(u32, 0), anim.gapAt(0));
    try testing.expectEqual(@as(u32, 100), anim.gapAt(1));
    try testing.expectEqual(@as(u64, 100), anim.durationMs());
    try testing.expectEqual(@as(usize, 4), anim.frameBytes());

    anim.setGapAt(0, 40);
    anim.setGapAt(1, 60);
    try testing.expectEqual(@as(u64, 100), anim.durationMs());
    try testing.expectEqual(@as(u32, 40), anim.root_gap_ms);
}

test "animation aggregates match linear scans after frame mutations" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var random_state = std.Random.DefaultPrng.init(0x414e_494d);
    const random = random_state.random();

    var anim: Animation = .{};
    defer anim.deinit(alloc);

    for (0..384) |_| {
        switch (random.uintLessThan(u8, 5)) {
            0, 1 => {
                const len = random.intRangeAtMost(usize, 1, 16);
                const gap = random.uintLessThan(u32, 100);
                if (random.boolean()) {
                    try anim.appendFrame(alloc, .{ .data = &.{}, .pending_len = len, .gap_ms = gap });
                } else {
                    const pixels = try alloc.alloc(u8, len);
                    errdefer alloc.free(pixels);
                    try anim.appendFrame(alloc, .{ .data = pixels, .gap_ms = gap });
                }
            },
            2 => {
                const index = random.uintLessThan(u32, anim.frameCount());
                anim.setGapAt(index, random.uintLessThan(u32, 100));
            },
            3 => if (anim.frames.items.len > 0) {
                const index = random.uintLessThan(usize, anim.frames.items.len);
                alloc.free(anim.removeFrame(index).data);
            },
            4 => if (anim.frames.items.len > 0) {
                const index = random.uintLessThan(usize, anim.frames.items.len);
                const frame = anim.frames.items[index];
                if (frame.isPending()) {
                    const pixels = try alloc.alloc(u8, frame.pending_len);
                    if (!anim.completeFrame(index, pixels)) {
                        alloc.free(pixels);
                        return error.TestUnexpectedResult;
                    }
                }
            },
            else => unreachable,
        }

        var gaps: u64 = anim.root_gap_ms;
        var bytes: usize = 0;
        var pending = false;
        for (anim.frames.items) |frame| {
            gaps += frame.gap_ms;
            bytes += if (frame.isPending()) frame.pending_len else frame.data.len;
            pending = pending or frame.isPending();
        }
        try testing.expectEqual(gaps, anim.durationMs());
        try testing.expectEqual(bytes, anim.frameBytes());
        try testing.expectEqual(pending, anim.hasPendingFrames());
    }
}
