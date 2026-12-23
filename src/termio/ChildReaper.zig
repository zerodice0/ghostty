//! Reap terminal children without holding up surface teardown. A reaper
//! can outlive the app, so it must not borrow any app or global state.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const c = @import("posix_c");

const initial_delay_ms = 10;
const max_delay_ms = 1000;

var outstanding: std.atomic.Value(usize) = .init(0);

/// Give the process group its first hangup and try to reap it. If it is
/// still our child, transfer sole responsibility for its PID to a worker.
/// The caller must have stopped any other waiter before calling this.
pub fn stop(pid: posix.pid_t) void {
    if (hangupAndReap(pid)) return;

    _ = outstanding.fetchAdd(1, .monotonic);
    // Keep the default stack size. The stack also holds the static TLS of
    // every loaded library, so a small one can be rejected as invalid.
    const thread = std.Thread.spawn(.{}, reap, .{pid}) catch {
        // If we are out of resources, still reap the child synchronously.
        reap(pid);
        return;
    };
    thread.detach();
}

/// Give outstanding children a single timeout in total, not per child.
/// Returns true if none remain, false if reapers are still working.
pub fn drain(timeout_ms: u32) bool {
    if (outstanding.load(.acquire) == 0) return true;
    if (timeout_ms == 0) return false;

    const deadline = monotonicNs() + @as(u64, timeout_ms) * std.time.ns_per_ms;
    while (true) {
        const now = monotonicNs();
        if (now >= deadline) return outstanding.load(.acquire) == 0;
        sleepNs(@min(deadline - now, initial_delay_ms * std.time.ns_per_ms));
        if (outstanding.load(.acquire) == 0) return true;
    }
}

fn reap(pid: posix.pid_t) void {
    defer _ = outstanding.fetchSub(1, .release);

    var delay_ms: u64 = initial_delay_ms;
    while (true) {
        sleepNs(delay_ms * std.time.ns_per_ms);
        if (hangupAndReap(pid)) return;
        delay_ms = @min(delay_ms * 2, max_delay_ms);
    }
}

fn hangupAndReap(pid: posix.pid_t) bool {
    // Check ownership without reaping: an unreaped child, even a zombie,
    // keeps its PID and its session's matching PGID from being reused.
    // We are the sole waiter after the process watcher stops. Never send
    // another signal once waitpid succeeds or reports ECHILD.
    if (!isChild(pid)) return true;

    if (processGroup(pid)) |pgid| {
        while (true) switch (posix.errno(c.killpg(pgid, c.SIGHUP))) {
            .INTR => continue,
            // The group may have already exited. Darwin can also deny
            // the signal with EPERM. In either case we still need to reap.
            .SUCCESS, .SRCH, .PERM => break,
            else => unreachable,
        };
    }

    while (true) {
        const rc = posix.system.waitpid(pid, null, std.c.W.NOHANG);
        switch (posix.errno(rc)) {
            .SUCCESS => return rc == pid,
            .INTR => continue,
            .CHILD => return true,
            else => unreachable,
        }
    }
}

fn processGroup(pid: posix.pid_t) ?posix.pid_t {
    // Before setsid, the child inherits our group. Only signal the group
    // created by setsid, whose ID is pinned by the child we own.
    const pgid = getpgid(pid) orelse return null;
    if (pgid != pid or pgid == (getpgid(0) orelse return null)) return null;
    return pgid;
}

fn getpgid(pid: posix.pid_t) ?posix.pid_t {
    while (true) {
        const rc = c.getpgid(pid);
        switch (posix.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return null,
        }
    }
}

// std.c does not expose waitid. Darwin's wait flags are missing there too.
const WaitId = struct {
    const Id = if (builtin.target.os.tag == .freebsd) i64 else c_uint;
    const pid: c_int = if (builtin.target.os.tag == .freebsd) 0 else 1; // P_PID
    const flags: c_int = std.c.W.NOHANG | (if (builtin.target.os.tag.isDarwin())
        0x04 | 0x20 // WEXITED | WNOWAIT
    else
        std.c.W.EXITED | std.c.W.NOWAIT);

    extern "c" fn waitid(c_int, Id, *std.c.siginfo_t, c_int) c_int;
};

fn isChild(pid: posix.pid_t) bool {
    var info: std.c.siginfo_t = undefined;
    while (true) switch (posix.errno(WaitId.waitid(WaitId.pid, @intCast(pid), &info, WaitId.flags))) {
        .SUCCESS => return true,
        .INTR => continue,
        .CHILD => return false,
        else => unreachable,
    };
}

fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) unreachable;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn sleepNs(ns: u64) void {
    var request: std.c.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var remaining: std.c.timespec = undefined;
    while (posix.errno(std.c.nanosleep(&request, &remaining)) == .INTR) request = remaining;
}

test "stop hands off a child that ignores SIGHUP and drain is bounded" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const pid = try startTestChild(true);
    defer cleanupTestChild(pid);
    const stop_start = monotonicNs();
    stop(pid);
    try std.testing.expect(monotonicNs() - stop_start < 2 * std.time.ns_per_s);

    const drain_start = monotonicNs();
    try std.testing.expect(!drain(50));
    const drain_elapsed = monotonicNs() - drain_start;
    try std.testing.expect(drain_elapsed >= 50 * std.time.ns_per_ms);
    try std.testing.expect(drain_elapsed < std.time.ns_per_s);

    try std.testing.expectEqual(posix.E.SUCCESS, posix.errno(std.c.kill(pid, .KILL)));
    try std.testing.expect(drain(2000));
    try expectReaped(pid);
}

test "stop hangs up and reaps an ordinary child" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const pid = try startTestChild(false);
    defer cleanupTestChild(pid);
    const start = monotonicNs();
    stop(pid);
    try std.testing.expect(drain(2000));
    try std.testing.expect(monotonicNs() - start < 3 * std.time.ns_per_s);
    try expectReaped(pid);
}

test "drain returns immediately when there are no outstanding children" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const start = monotonicNs();
    try std.testing.expect(drain(5000));
    try std.testing.expect(monotonicNs() - start < std.time.ns_per_s);
}

fn startTestChild(ignore_hup: bool) !posix.pid_t {
    const fd = @import("../lib/compat/fd.zig");
    const ready = try fd.pipe2(.{ .CLOEXEC = true });
    defer fd.close(ready[0]);
    const pid = posix.system.fork();
    if (pid == 0) {
        if (std.c.setsid() != -1) {
            const sa: posix.Sigaction = .{
                .handler = .{ .handler = if (ignore_hup) posix.SIG.IGN else posix.SIG.DFL },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.HUP, &sa, null);
            var mask = posix.sigemptyset();
            posix.sigaddset(&mask, .HUP);
            posix.sigprocmask(posix.SIG.UNBLOCK, &mask, null);

            // A natural exit also bounds the test if stop starts blocking.
            const argv = [_:null]?[*:0]const u8{ "/bin/sleep", "4" };
            const envp = [_:null]?[*:0]const u8{};
            _ = std.c.execve("/bin/sleep", &argv, &envp);
        }
        _ = posix.system.write(ready[1], "x", 1);
        std.c._exit(1);
    }
    fd.close(ready[1]);
    if (pid < 0) return error.ForkFailed;
    errdefer cleanupTestChild(pid);

    // The pipe closes on successful exec, after setsid and signal setup.
    var failed: [1]u8 = undefined;
    if (try posix.read(ready[0], &failed) != 0) return error.ChildSetupFailed;
    return pid;
}

fn expectReaped(pid: posix.pid_t) !void {
    while (true) {
        const err = posix.errno(posix.system.waitpid(pid, null, std.c.W.NOHANG));
        if (err == .INTR) continue;
        return std.testing.expectEqual(posix.E.CHILD, err);
    }
}

fn cleanupTestChild(pid: posix.pid_t) void {
    if (!isChild(pid)) return;
    _ = std.c.kill(pid, .KILL);
    if (!drain(2000)) return;
    while (posix.errno(posix.system.waitpid(pid, null, 0)) == .INTR) {}
}
