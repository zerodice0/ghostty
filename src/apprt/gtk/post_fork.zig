const std = @import("std");

const gio = @import("gio");
const global = @import("../../global.zig");

const log = std.log.scoped(.gtk_post_fork);

const configpkg = @import("../../config.zig");
const internal_os = @import("../../os/main.zig");
const Command = @import("../../Command.zig");
const cgroup = @import("./cgroup.zig");

const Application = @import("class/application.zig").Application;

pub const scope_timeout_ms = 250;
pub const scope_poll_interval_ms = 1;

pub const PostForkInfo = struct {
    gtk_single_instance: configpkg.Config.GtkSingleInstance,
    linux_cgroup: configpkg.Config.LinuxCgroup,
    linux_cgroup_hard_fail: bool,
    linux_cgroup_memory_limit: ?u64,
    linux_cgroup_processes_limit: ?u64,

    pub fn init(cfg: *const configpkg.Config) PostForkInfo {
        return .{
            .gtk_single_instance = cfg.@"gtk-single-instance",
            .linux_cgroup = cfg.@"linux-cgroup",
            .linux_cgroup_hard_fail = cfg.@"linux-cgroup-hard-fail",
            .linux_cgroup_memory_limit = cfg.@"linux-cgroup-memory-limit",
            .linux_cgroup_processes_limit = cfg.@"linux-cgroup-processes-limit",
        };
    }

    pub fn preFork(self: PostForkInfo) ?Command.ForkGate {
        if (!(self.scopeRequested() orelse false)) return null;
        // If the gate cannot be opened, the child checks its cgroup directly.
        return Command.ForkGate.init();
    }

    fn scopeRequested(self: PostForkInfo) ?bool {
        return switch (self.linux_cgroup) {
            .always => true,
            .never => false,
            .@"single-instance" => switch (self.gtk_single_instance) {
                .true => true,
                .false => false,
                .detect => null,
            },
        };
    }
};

/// If we are configured to do so, tell `systemd` to move the new child PID into
/// a transient `systemd` scope with the configured resource limits.
///
/// If we are configured to hard fail, log an error message and return an error
/// code if we don't detect the move in time.
pub fn postFork(cmd: *Command) Command.PostForkError!void {
    var outcome: Command.ForkGate.Outcome = .failed;
    defer if (cmd.fork_gate_fd) |fd| Command.ForkGate.report(fd, outcome);

    if (!(cmd.rt_post_fork_info.scopeRequested() orelse {
        log.err("gtk-single-instance is set to detect which should be impossible!", .{});
        return error.PostForkError;
    })) return;

    const pid: u32 = @intCast(cmd.pid orelse {
        log.err("PID of child not known!", .{});
        return error.PostForkError;
    });

    var expected_cgroup_buf: [256]u8 = undefined;
    const expected_cgroup = cgroup.fmtScope(&expected_cgroup_buf, pid);

    log.debug("beginning transition to transient systemd scope {s}", .{expected_cgroup});

    const app = Application.default();

    const dbus = app.as(gio.Application).getDbusConnection() orelse {
        if (cmd.rt_post_fork_info.linux_cgroup_hard_fail) {
            log.err("dbus connection required for cgroup isolation, exiting", .{});
            return error.PostForkError;
        }
        return;
    };

    cgroup.createScope(
        dbus,
        pid,
        .{
            .memory_high = cmd.rt_post_fork_info.linux_cgroup_memory_limit,
            .tasks_max = cmd.rt_post_fork_info.linux_cgroup_processes_limit,
        },
    ) catch |err| {
        if (cmd.rt_post_fork_info.linux_cgroup_hard_fail) {
            log.err("unable to create transient systemd scope {s}: {t}", .{ expected_cgroup, err });
            return error.PostForkError;
        }
        log.warn("unable to create transient systemd scope {s}: {t}", .{ expected_cgroup, err });
        return;
    };

    const start: std.Io.Timestamp = .now(global.io(), .awake);
    while (start.untilNow(global.io(), .awake).toMilliseconds() < scope_timeout_ms) {
        if (inScope(pid, expected_cgroup)) {
            outcome = .moved;
            log.debug("transition to transient systemd scope {s} complete", .{expected_cgroup});
            return;
        }

        std.Io.sleep(global.io(), .fromMilliseconds(scope_poll_interval_ms), .awake) catch unreachable;
    }

    if (cmd.rt_post_fork_info.linux_cgroup_hard_fail) {
        log.err("transition to new transient systemd scope {s} took too long", .{expected_cgroup});
        return error.PostForkError;
    }
    log.warn("transition to transient systemd scope {s} took too long", .{expected_cgroup});
}

pub fn inScope(pid: u32, expected_cgroup: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const path = internal_os.cgroup.current(&buf, pid) orelse return false;
    const index = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
    return std.mem.eql(u8, path[index + 1 ..], expected_cgroup);
}
