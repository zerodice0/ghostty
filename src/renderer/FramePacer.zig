//! Delays drawing while output is continuous, so that the renderer draws
//! about one frame per display refresh rather than frames that are replaced
//! before anyone sees them.
//!
//! Once the apprt commits a frame, nothing drawn afterwards can be displayed
//! before the next refresh. A draw in that window waits until shortly before
//! the refresh, when it includes the most output and still arrives in time.
//! Outside of that window, or if the timing is unknown, draws are immediate.
//! An apprt that never calls `tick` is never delayed.
const FramePacer = @This();

const std = @import("std");

const ms = std.time.ns_per_ms;

/// Spare time between the expected end of a draw and the refresh.
const slack = ms;

/// The time of the last commit in nanoseconds, or zero if it didn't directly
/// follow another one. The clock then isn't in phase with the display.
committed: std.atomic.Value(u64) = .init(0),

/// The display refresh interval in nanoseconds.
interval: std.atomic.Value(u64) = .init(0),

/// Only accessed by the apprt thread.
previous_commit: u64 = 0,

/// The rest is only accessed by the render thread.
started: u64 = 0,

/// The start of the last draw which produced a frame.
drawn: u64 = 0,

/// A decaying maximum of the time it takes to produce a frame.
cost: u64 = 0,

/// The apprt commits the latest frame for display.
pub fn tick(self: *FramePacer, now: u64, interval: u64) void {
    const elapsed = now -| self.previous_commit;
    self.previous_commit = now;
    self.interval.store(interval, .monotonic);
    self.committed.store(
        if (elapsed <= interval + interval / 2) now else 0,
        .monotonic,
    );
}

/// The renderer starts to produce a frame.
pub fn begin(self: *FramePacer, now: u64) void {
    self.started = now;
}

/// The frame is ready for the apprt.
pub fn end(self: *FramePacer, now: u64) void {
    self.drawn = self.started;
    self.cost = @max(now -| self.started, self.cost - self.cost / 8);
}

/// Returns the time in nanoseconds to wait before drawing.
pub fn delay(self: *const FramePacer, now: u64) u64 {
    const committed = self.committed.load(.monotonic);
    const interval = self.interval.load(.monotonic);
    if (committed == 0 or now < committed or now - committed >= interval) return 0;

    // Updates which are slower than the display don't need pacing.
    if (now -| self.drawn >= interval - interval / 4) return 0;

    const margin = @min(self.cost + self.cost / 2 + slack, interval / 2);
    const deadline = committed + interval - margin;
    if (now < deadline) return deadline - now;

    // This refresh already has a frame, so aim for the next one.
    if (self.drawn + ms >= deadline) return deadline + interval - now;
    return 0;
}

test "sparse updates draw immediately" {
    const testing = std.testing;
    const interval = 16 * ms;
    var pacer: FramePacer = .{};
    try testing.expectEqual(0, pacer.delay(1000 * ms));

    // The first frame after a pause isn't in phase with the display.
    pacer.begin(1000 * ms);
    pacer.end(1001 * ms);
    pacer.tick(1002 * ms, interval);
    try testing.expectEqual(0, pacer.delay(1003 * ms));

    // The next one is, but it is over once the display refreshed again.
    pacer.begin(1003 * ms);
    pacer.end(1004 * ms);
    pacer.tick(1010 * ms, interval);
    try testing.expect(pacer.delay(1011 * ms) > 0);
    try testing.expectEqual(0, pacer.delay(1026 * ms));

    // An update as slow as the display.
    try testing.expectEqual(0, pacer.delay(1016 * ms));
}

test "continuous updates draw once per refresh" {
    const testing = std.testing;
    const interval = 16 * ms;
    const cost = 2 * ms;
    var pacer: FramePacer = .{};

    // Updates arrive faster than they are drawn, and each refresh commits
    // the latest frame.
    var frames: usize = 0;
    var latest: u64 = 0;
    var refresh: u64 = 1000 * ms;
    var now: u64 = refresh;
    while (now < 2000 * ms) {
        const start = now + pacer.delay(now);
        while (refresh <= start) : (refresh += interval) {
            // The displayed frame is recent.
            if (refresh > 1050 * ms) try testing.expect(refresh - latest <= 5 * ms);
            pacer.tick(refresh, interval);
        }
        pacer.begin(start);
        latest = start;
        now = start + cost;
        pacer.end(now);
        frames += 1;
    }
    try testing.expect(frames >= 62 and frames <= 75);
}
