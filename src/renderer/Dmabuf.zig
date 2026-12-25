//! A DMABUF frame produced by exporting a GPU texture.
//! This may be used on apprts like GTK that require us to manually
//! export each frame and import them as textures in their UI scene graphs.
//!
//! Note that DMABUFs are independent of the graphics API used:
//! the OpenGL renderer allocates them with GBM, and Vulkan can
//! export them with a KHR external memory implementation. Therefore
//! this struct has to be placed parallel to the renderer
//! implementations.
pub const Dmabuf = @This();
pub const std = @import("std");

/// The maximum number of planes in a DMABUF that we support.
/// This matches the maximum found in apprts such as GTK.
pub const max_planes = 4;

/// Width of the texture in device pixels.
width: u32,

/// Height of the texture in device pixels.
height: u32,

/// DRM fourcc of the pixel format.
/// Ghostty renders RGBA/BGRA8 premultiplied.
fourcc: u32,

/// DRM modifier of the format.
modifier: u64,

/// Whether the data is premultiplied.
/// Ghostty's GL renderers output premultiplied alpha.
premultiplied: bool,

/// The DMABUF planes for a presented frame. The DMABUF owns the fds
/// and must either call `deinit` manually, or pass them to an apprt
/// that consumes them.
planes: Planes,

/// Damage relative to the preceding exported frame, not this buffer's
/// preceding contents. The consumer may use it only with the matching base.
update: Update = .{},

/// A full-width, half-open band of pixels, measured from the top.
pub const Band = struct {
    start: u32,
    end: u32,

    pub fn height(self: Band) u32 {
        return self.end - self.start;
    }

    pub fn flipped(self: Band, surface_height: u32) Band {
        return .{ .start = surface_height - self.end, .end = surface_height - self.start };
    }
};

pub const Damage = union(enum) {
    full,
    none,
    band: Band,

    pub fn merged(self: Damage, other: Damage) Damage {
        return switch (self) {
            .full => .full,
            .none => other,
            .band => |a| switch (other) {
                .full => .full,
                .none => self,
                .band => |b| .{ .band = .{
                    .start = @min(a.start, b.start),
                    .end = @max(a.end, b.end),
                } },
            },
        };
    }
};

pub const Update = struct {
    base: u64 = 0,
    serial: u64 = 0,
    damage: Damage = .full,

    pub fn foldDropped(self: *Update, dropped: Update) void {
        if (self.base != dropped.serial or dropped.serial == 0) {
            self.damage = .full;
            return;
        }
        self.base = dropped.base;
        self.damage = self.damage.merged(dropped.damage);
    }

    pub fn since(self: Update, serial: u64) Damage {
        return if (serial != 0 and serial == self.base) self.damage else .full;
    }
};

/// Both the GL target and its exported frame own a reference. The target
/// can write the storage again only once the consumer has released it.
pub const Lease = struct {
    alloc: std.mem.Allocator,
    refs: std.atomic.Value(u8) = .init(1),

    pub fn shared(self: *const Lease) bool {
        return self.refs.load(.acquire) != 1;
    }

    pub fn retain(self: *Lease) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Lease) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) self.alloc.destroy(self);
    }
};

pub const Planes = struct {
    /// Number of planes. Valid planes are `planes[0..count]`.
    count: u8,

    /// File descriptor for each plane.
    fds: [max_planes]std.posix.fd_t = @splat(-1),

    /// Offset into the DMABUF where each plane starts, in bytes.
    offsets: [max_planes]c_int = @splat(0),

    /// Strides of each plane, in bytes.
    strides: [max_planes]c_int = @splat(0),

    lease: ?*Lease = null,

    /// Close all valid fds and release the backing storage.
    pub fn deinit(self: Planes) void {
        for (self.fds[0..self.count]) |fd| {
            if (fd >= 0) _ = std.posix.system.close(fd);
        }
        if (self.lease) |lease| lease.release();
    }

    /// Validate the current planes. If any plane failed to export
    /// and has an invalid FD, we close all the known valid FDs
    /// and bail.
    pub fn validate(self: Planes) error{BadDmabuf}!void {
        var n_valid: usize = 0;
        while (n_valid < self.count) : (n_valid += 1) {
            if (self.fds[n_valid] < 0) {
                for (self.fds[0..n_valid]) |bad| _ = std.posix.system.close(bad);
                return error.BadDmabuf;
            }
        }
    }
};

pub fn deinit(self: Dmabuf) void {
    self.planes.deinit();
}

test "DMABUF damage accumulates independently in each export slot" {
    const expectEqual = std.testing.expectEqual;
    var slots: [3]Damage = @splat(.full);
    for (0..3) |i| {
        for (&slots) |*slot| slot.* = slot.merged(.{ .band = .{ .start = 20, .end = 30 } });
        try expectEqual(Damage.full, slots[i]);
        slots[i] = .none;
    }

    for (&slots) |*slot| slot.* = slot.merged(.{ .band = .{ .start = 40, .end = 50 } });
    try expectEqual(Damage{ .band = .{ .start = 20, .end = 50 } }, slots[0]);
    slots[0] = .none;
    for (&slots) |*slot| slot.* = slot.merged(.none);
    try expectEqual(Damage.none, slots[0]);
    try expectEqual(Damage{ .band = .{ .start = 40, .end = 50 } }, slots[2]);

    for (&slots) |*slot| slot.* = slot.merged(.full);
    try expectEqual(Damage.full, slots[0]);
    try expectEqual(Damage.full, slots[2]);
}

test "DMABUF damage folds dropped frames and rejects an unmatched texture" {
    const expectEqual = std.testing.expectEqual;
    const a: Update = .{ .base = 1, .serial = 2, .damage = .{ .band = .{ .start = 10, .end = 19 } } };
    var b: Update = .{ .base = 2, .serial = 3, .damage = .{ .band = .{ .start = 30, .end = 40 } } };
    b.foldDropped(a);
    var c: Update = .{ .base = 3, .serial = 4, .damage = .none };
    c.foldDropped(b);
    try expectEqual(Damage{ .band = .{ .start = 10, .end = 40 } }, c.since(1));
    try expectEqual(Damage.full, c.since(2));
    try expectEqual(Damage.full, c.since(0));

    var gap: Update = .{ .base = 5, .serial = 6, .damage = .none };
    gap.foldDropped(c);
    try expectEqual(Damage.full, gap.since(5));
    var resized: Update = .{ .base = 6, .serial = 7 };
    resized.foldDropped(gap);
    try expectEqual(Damage.full, resized.since(5));
}

test "DMABUF damage flips the first and last pixels without shifting the band" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(Band{ .start = 99, .end = 100 }, (Band{ .start = 0, .end = 1 }).flipped(100));
    try expectEqual(Band{ .start = 0, .end = 1 }, (Band{ .start = 99, .end = 100 }).flipped(100));
    try expectEqual(Band{ .start = 50, .end = 80 }, (Band{ .start = 20, .end = 50 }).flipped(100));
}
