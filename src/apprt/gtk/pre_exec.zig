const std = @import("std");

const log = std.log.scoped(.gtk_pre_exec);

const configpkg = @import("../../config.zig");
const global = @import("../../global.zig");

const Command = @import("../../Command.zig");
const cgroup = @import("./cgroup.zig");
const post_fork = @import("post_fork.zig");

pub const PreExecInfo = struct {
    gtk_single_instance: configpkg.Config.GtkSingleInstance,
    linux_cgroup: configpkg.Config.LinuxCgroup,
    linux_cgroup_hard_fail: bool,

    pub fn init(cfg: *const configpkg.Config) PreExecInfo {
        return .{
            .gtk_single_instance = cfg.@"gtk-single-instance",
            .linux_cgroup = cfg.@"linux-cgroup",
            .linux_cgroup_hard_fail = cfg.@"linux-cgroup-hard-fail",
        };
    }
};

/// Wait for the parent to confirm the move to a transient systemd scope.
/// If there is no gate, check the current cgroup directly. Bound either wait
/// so a stalled transition can't indefinitely delay exec.
pub fn preExec(cmd: *Command) ?u8 {
    switch (cmd.rt_pre_exec_info.linux_cgroup) {
        .always => {},
        .never => return null,
        .@"single-instance" => switch (cmd.rt_pre_exec_info.gtk_single_instance) {
            .true => {},
            .false => return null,
            .detect => {
                log.err("gtk-single-instance is set to detect", .{});
                return 127;
            },
        },
    }

    const moved = if (cmd.fork_gate_fd) |fd|
        Command.ForkGate.wait(fd, post_fork.scope_timeout_ms) == .moved
    else
        waitForScope();
    if (!moved and cmd.rt_pre_exec_info.linux_cgroup_hard_fail) {
        log.err("transition to new transient systemd scope took too long", .{});
        return 127;
    }

    return null;
}

fn waitForScope() bool {
    const pid: u32 = @intCast(std.os.linux.getpid());
    var expected_cgroup_buf: [256]u8 = undefined;
    const expected_cgroup = cgroup.fmtScope(&expected_cgroup_buf, pid);

    const start: std.Io.Timestamp = .now(global.io(), .awake);
    while (start.untilNow(global.io(), .awake).toMilliseconds() < post_fork.scope_timeout_ms) {
        if (post_fork.inScope(pid, expected_cgroup)) return true;
        std.Io.sleep(global.io(), .fromMilliseconds(post_fork.scope_poll_interval_ms), .awake) catch unreachable;
    }
    return false;
}
