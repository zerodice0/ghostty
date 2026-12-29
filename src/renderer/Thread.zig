//! Represents the renderer thread logic. The renderer thread is able to
//! be woken up to render.
pub const Thread = @This();

const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const crash = @import("../crash/main.zig");
const internal_os = @import("../os/main.zig");
const rendererpkg = @import("../renderer.zig");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const terminalpkg = @import("../terminal/main.zig");
const BlockingQueue = @import("../datastruct/main.zig").BlockingQueue;

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.renderer_thread);

const CURSOR_BLINK_INTERVAL = 600;

/// How long the cursor keeps blinking without output or a focus change
/// before it stays lit. Each blink wakes us, the apprt, the display server,
/// and the GPU, which is nearly all the work an idle terminal does. This is
/// the default of the GTK setting for the same purpose.
const CURSOR_BLINK_TIMEOUT = 10_000;
const GPU_IDLE_INTERVAL_MS = 2_000;
/// A hidden surface keeps its graphics context for this long so quick tab
/// switches do not pay for context teardown and recreation.
const HIDDEN_CONTEXT_RELEASE_MS = 10_000;
const supports_idle_release = rendererpkg.Renderer.supports_idle_release;

const GpuIdleTimer = if (supports_idle_release) struct {
    handle: xev.Timer,
    completion: xev.Completion = .{},
} else void;

/// Whether calls to `drawFrame` must be done from the app thread.
///
/// The type used for sending messages to the IO thread. For now this is
/// hardcoded with a capacity. We can make this a comptime parameter in
/// the future if we want it configurable.
pub const Mailbox = BlockingQueue(rendererpkg.Message, 64);

/// Allocator used for some state
alloc: std.mem.Allocator,

/// The main event loop for the application. The user data of this loop
/// is always the allocator used to create the loop. This is a convenience
/// so that users of the loop always have an allocator.
loop: xev.Loop,

/// This can be used to wake up the renderer and force a render safely from
/// any thread.
wakeup: xev.Async,
wakeup_c: xev.Completion = .{},

/// This can be used to stop the renderer on the next loop iteration.
stop: xev.Async,
stop_c: xev.Completion = .{},

/// The timer used for animations (custom shaders, Kitty graphics).
/// Normal rendering is driven by wakeup messages instead.
render_h: xev.Timer,
render_c: xev.Completion = .{},
render_c_cancel: xev.Completion = .{},

/// The timer which delays rendering of continuous output, see `FramePacer`.
pace_h: xev.Timer,
pace_c: xev.Completion = .{},

/// One pending deadline, first for GPU release and then for driver cleanup.
gpu_idle_timer: GpuIdleTimer,

/// The kind of work the currently scheduled animation wake needs,
/// stored when the timer is armed.
animation_wake: rendererpkg.Renderer.AnimationWake.Kind = .draw,

/// This async is used to force a draw immediately. This does not
/// coalesce like the wakeup does.
draw_now: xev.Async,
draw_now_c: xev.Completion = .{},

/// The timer used for cursor blinking
cursor_h: xev.Timer,
cursor_c: xev.Completion = .{},
cursor_c_cancel: xev.Completion = .{},
cursor_deadline: ?std.Io.Timestamp = null,

/// When the cursor stops blinking. Null once it has stopped, until the next
/// `resetCursorPhase`.
cursor_blink_end: ?std.Io.Timestamp = null,

/// Incremental scrollback compression scheduling.
compression: Compression = undefined,
history_reflow: HistoryReflow,

/// The surface we're rendering to.
surface: *apprt.Surface,

/// The underlying renderer implementation.
renderer: *rendererpkg.Renderer,

/// Pointer to the shared state that is used to generate the final render.
state: *rendererpkg.State,

/// The mailbox that can be used to send this thread messages. Note
/// this is a blocking queue so if it is full you will get errors (or block).
mailbox: *Mailbox,

/// Configuration we need derived from the main config.
config: DerivedConfig,

flags: packed struct {
    /// This is true when a blinking cursor should be visible and false
    /// when it should not be visible. This is toggled on a timer by the
    /// thread automatically.
    cursor_blink_visible: bool = false,

    /// This is true when the inspector is active.
    has_inspector: bool = false,

    /// This is true when the view is visible. This is used to determine
    /// if we should be rendering or not.
    visible: bool = true,

    /// This is true when the view is focused. This defaults to true
    /// and it is up to the apprt to set the correct value.
    focused: bool = true,
} = .{},

pub const DerivedConfig = struct {
    scrollback_compression: bool,

    pub fn init(config: *const configpkg.Config) DerivedConfig {
        return .{
            .scrollback_compression = config.@"scrollback-compression",
        };
    }
};

/// Initialize the thread. This does not START the thread. This only sets
/// up all the internal state necessary prior to starting the thread. It
/// is up to the caller to start the thread with the threadMain entrypoint.
pub fn init(
    alloc: Allocator,
    config: *const configpkg.Config,
    surface: *apprt.Surface,
    renderer_impl: *rendererpkg.Renderer,
    state: *rendererpkg.State,
) !Thread {
    // Create our event loop.
    var loop = try xev.Loop.init(.{});
    errdefer loop.deinit();

    // This async handle is used to "wake up" the renderer and force a render.
    var wakeup_h = try xev.Async.init();
    errdefer wakeup_h.deinit();

    // This async handle is used to stop the loop and force the thread to end.
    var stop_h = try xev.Async.init();
    errdefer stop_h.deinit();

    // The primary timer for rendering.
    var render_h = try xev.Timer.init();
    errdefer render_h.deinit();

    // Delays rendering of continuous output.
    var pace_h = try xev.Timer.init();
    errdefer pace_h.deinit();

    var gpu_idle_timer: GpuIdleTimer = if (supports_idle_release)
        .{ .handle = try xev.Timer.init() }
    else {};
    errdefer if (supports_idle_release) gpu_idle_timer.handle.deinit();

    // Draw now async, see comments.
    var draw_now = try xev.Async.init();
    errdefer draw_now.deinit();

    // Setup a timer for blinking the cursor
    var cursor_timer = try xev.Timer.init();
    errdefer cursor_timer.deinit();

    var history_timer = try xev.Timer.init();
    errdefer history_timer.deinit();

    // The mailbox for messaging this thread
    var mailbox = try Mailbox.create(alloc);
    errdefer mailbox.destroy(alloc);

    var result: Thread = .{
        .alloc = alloc,
        .config = .init(config),
        .loop = loop,
        .wakeup = wakeup_h,
        .stop = stop_h,
        .render_h = render_h,
        .pace_h = pace_h,
        .gpu_idle_timer = gpu_idle_timer,
        .draw_now = draw_now,
        .cursor_h = cursor_timer,
        .history_reflow = .{ .timer = history_timer },
        .surface = surface,
        .renderer = renderer_impl,
        .state = state,
        .mailbox = mailbox,
    };

    // Only enable compression if we have it enabled... save some
    // minor resources.
    if (comptime terminalpkg.compression_enabled) {
        result.compression = try .init();
    }

    return result;
}

/// Clean up the thread. This is only safe to call once the thread
/// completes executing; the caller must join prior to this.
pub fn deinit(self: *Thread) void {
    self.stop.deinit();
    self.wakeup.deinit();
    self.render_h.deinit();
    self.pace_h.deinit();
    if (supports_idle_release) self.gpu_idle_timer.handle.deinit();
    self.draw_now.deinit();
    self.cursor_h.deinit();
    self.history_reflow.timer.deinit();
    if (comptime terminalpkg.compression_enabled)
        self.compression.deinit();
    self.loop.deinit();

    // Nothing can possibly access the mailbox anymore, destroy it.
    self.mailbox.destroy(self.alloc);
}

/// The main entrypoint for the thread.
pub fn threadMain(self: *Thread) void {
    // Call child function so we can use errors...
    self.threadMain_() catch |err| {
        // In the future, we should expose this on the thread struct.
        log.warn("error in renderer err={}", .{err});
    };
}

fn threadMain_(self: *Thread) !void {
    defer log.debug("renderer thread exited", .{});

    // Right now, on Darwin, `std.Thread.setName` can only name the current
    // thread, and we have no way to get the current thread from within it,
    // so instead we use this code to name the thread instead.
    if (builtin.target.os.tag.isDarwin()) {
        internal_os.macos.pthread_setname_np(&"renderer".*);
    }

    // Setup our crash metadata
    crash.sentry.thread_state = .{
        .type = .renderer,
        .surface = self.renderer.surface_mailbox.surface,
    };
    defer crash.sentry.thread_state = null;

    // Setup our thread QoS
    self.setQosClass();

    // Run our loop start/end callbacks if the renderer cares.
    const has_loop = @hasDecl(rendererpkg.Renderer, "loopEnter");
    if (has_loop) try self.renderer.loopEnter(self);
    defer if (has_loop) self.renderer.loopExit();

    // Run our thread start/end callbacks. This is important because some
    // renderers have to do per-thread setup. For example, OpenGL has to set
    // some thread-local state since that is how it works.
    try self.renderer.threadEnter(self.surface);
    defer self.renderer.threadExit();

    // Start the async handlers
    self.wakeup.wait(&self.loop, &self.wakeup_c, Thread, self, wakeupCallback);
    self.stop.wait(&self.loop, &self.stop_c, Thread, self, stopCallback);
    self.draw_now.wait(&self.loop, &self.draw_now_c, Thread, self, drawNowCallback);

    // Send an initial wakeup message so that we render right away.
    try self.wakeup.notify();

    // Arm the animation timer in case the renderer already needs
    // animation wakes (e.g. custom shaders loaded at startup).
    self.armAnimationTimer();

    // Run
    log.debug("starting renderer thread", .{});
    defer log.debug("starting renderer thread shutdown", .{});
    _ = try self.loop.run(.until_done);
}

fn setQosClass(self: *const Thread) void {
    // Thread QoS classes are only relevant on macOS.
    if (comptime !builtin.target.os.tag.isDarwin()) return;

    const class: internal_os.macos.QosClass = class: {
        // If we aren't visible (our view is fully occluded) then we
        // always drop our rendering priority down because it's just
        // mostly wasted work.
        //
        // The renderer itself should be doing this as well (for example
        // Metal will stop our DisplayLink) but this also helps with
        // general forced updates and CPU usage i.e. a rebuild cells call.
        if (!self.flags.visible) break :class .utility;

        // If we're not focused, but we're visible, then we set a higher
        // than default priority because framerates still matter but it isn't
        // as important as when we're focused.
        if (!self.flags.focused) break :class .user_initiated;

        // We are focused and visible, we are the definition of user interactive.
        break :class .user_interactive;
    };

    if (internal_os.macos.setQosClass(class)) {
        log.debug("thread QoS class set class={}", .{class});
    } else |err| {
        log.warn("error setting QoS class err={}", .{err});
    }
}

/// Drain the mailbox.
fn drainMailbox(self: *Thread) !void {
    // There's probably a more elegant way to do this...
    //
    // This is effectively an @autoreleasepool{} block, which we need in
    // order to ensure that autoreleased objects are properly released.
    const pool = if (builtin.target.os.tag.isDarwin())
        @import("objc").AutoreleasePool.init()
    else
        void;
    defer if (builtin.target.os.tag.isDarwin()) pool.deinit();

    while (self.mailbox.pop(global.io())) |message| {
        log.debug("mailbox message={}", .{message});
        switch (message) {
            .crash => @panic("crash request, crashing intentionally"),

            .visible => |v| visible: {
                // If our state didn't change we do nothing.
                if (self.flags.visible == v) break :visible;

                // Set our visible state
                self.flags.visible = v;

                // Visibility affects our QoS class
                self.setQosClass();

                if (!v) self.stopCursorTimer();
                self.renderer.setVisible(v);
                if (comptime supports_idle_release) {
                    if (!v) self.maybeArmGpuIdleTimer();
                }
            },

            .focus => |v| focus: {
                // If our state didn't change we do nothing.
                if (self.flags.focused == v) break :focus;

                // Set our state
                self.flags.focused = v;

                // Focus affects our QoS class
                self.setQosClass();

                // Set it on the renderer
                try self.renderer.setFocus(v);

                // Focus gates custom shader animation, so re-arm
                // the animation timer for the new state.
                self.armAnimationTimer();

                if (v) self.resetCursorPhase();
            },

            .reset_cursor_blink => self.resetCursorPhase(),

            .font_grid => |grid| {
                self.renderer.setFontGrid(grid.grid);
                grid.set.deref(grid.old_key);
            },

            .presentation_health => |v| self.renderer.setPresentationHealth(v),

            .resize => |v| self.renderer.setScreenSize(v),

            .change_config => |config| {
                defer config.alloc.destroy(config.thread);
                defer config.alloc.destroy(config.impl);
                try self.changeConfig(config.thread);
                try self.renderer.changeConfig(config.impl);

                // The config affects what animation wakes the
                // renderer needs (custom shaders, animation mode).
                self.armAnimationTimer();
            },

            .search_viewport_matches => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_matches) |*m| m.arena.deinit();
                self.renderer.search_matches = v;
                self.renderer.search_matches_dirty = true;
            },

            .search_selected_match => |v| {
                // Note we don't free the new value because we expect our
                // allocators to match.
                if (self.renderer.search_selected_match) |*m| m.arena.deinit();
                self.renderer.search_selected_match = v;
                self.renderer.search_matches_dirty = true;
            },

            .inspector => |v| {
                self.flags.has_inspector = v;
            },

            .macos_display_id => |v| {
                if (@hasDecl(rendererpkg.Renderer, "setMacOSDisplayID")) {
                    try self.renderer.setMacOSDisplayID(v, &self.draw_now);
                }
            },
        }
    }
}

fn changeConfig(self: *Thread, config: *const DerivedConfig) !void {
    // A newly enabled scheduler must reconsider existing history even when no
    // terminal activity occurred while compression was disabled.
    if (comptime terminalpkg.compression_enabled) {
        if (!self.config.scrollback_compression and
            config.scrollback_compression)
        {
            self.compression.activity = null;
            self.compression.timing = .{};
            self.compression.pending = false;
        }
    }

    self.config = config.*;
}

/// Trigger a draw. This will not update frame data or anything, it will
/// just trigger a draw/paint.
fn drawFrame(self: *Thread, now: bool) void {
    // If we're invisible, we do not draw.
    if (!self.flags.visible) return;

    self.renderer.flushAccessibility(self.state);

    // If the renderer is managing a vsync on its own, we only draw
    // when we're forced to via `now`.
    if (!now and self.renderer.hasVsync()) return;

    self.renderer.drawFrame(false) catch |err|
        log.warn("error drawing err={}", .{err});

    if (comptime supports_idle_release) self.maybeArmGpuIdleTimer();
}

fn maybeArmGpuIdleTimer(self: *Thread) void {
    const state = self.renderer.gpu_idle;
    if (state == .none) return;
    if (self.gpu_idle_timer.completion.state() != .dead) return;

    const delay_ms: u64 = if (state == .context) delay: {
        const action = gpuIdleAction(state, rendererpkg.Renderer.monotonicNow());
        break :delay switch (action) {
            .wait => |v| v,
            else => 1,
        };
    } else GPU_IDLE_INTERVAL_MS;
    self.armGpuIdleTimer(delay_ms);
}

fn armGpuIdleTimer(self: *Thread, delay_ms: u64) void {
    // libxev can schedule relative to the time cached before drawing.
    // Start the deadline at the end so it doesn't wake early on idle.
    switch (xev.backend) {
        inline else => |tag| @field(self.loop.backend, @tagName(tag)).update_now(),
    }
    self.gpu_idle_timer.handle.run(
        &self.loop,
        &self.gpu_idle_timer.completion,
        delay_ms,
        Thread,
        self,
        gpuIdleTimerCallback,
    );
}

const GpuIdleAction = union(enum) {
    none,
    wait: u64,
    release,
    cleanup,
    context,
};

fn gpuIdleAction(state: rendererpkg.Renderer.GpuIdle, now: u64) GpuIdleAction {
    const interval_ms: u64, const since: u64 = switch (state) {
        .none => return .none,
        .release, .cleanup => |since| .{ GPU_IDLE_INTERVAL_MS, since },
        .context => |since| .{ HIDDEN_CONTEXT_RELEASE_MS, since },
    };
    const remaining = (interval_ms * std.time.ns_per_ms) -| (now -| since);
    if (remaining != 0) return .{ .wait = (remaining + std.time.ns_per_ms - 1) / std.time.ns_per_ms };
    return switch (state) {
        .release => .release,
        .cleanup => .cleanup,
        .context => .context,
        .none => unreachable,
    };
}

fn gpuIdleTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.warn("error in GPU idle timer err={}", .{err});
        return .disarm;
    };
    const self = self_.?;
    const impl = self.renderer;
    const state = impl.gpu_idle;
    if (state == .none) return .disarm;
    // The hidden-context release is valid even while the widget is
    // unrealized; the other idle actions need a realized display.
    if (state != .context and !impl.display_realized.load(.monotonic)) return .disarm;

    // A draw replaces a pending cleanup with a fresh release deadline.
    // Neither a draw nor a hide needs to reset an already active timer.
    const action = gpuIdleAction(state, rendererpkg.Renderer.monotonicNow());
    switch (action) {
        .none => unreachable,
        .wait => |delay_ms| self.armGpuIdleTimer(delay_ms),
        .release, .cleanup => {
            impl.draw_mutex.lockUncancelable(global.io());
            defer impl.draw_mutex.unlock(global.io());

            if (!impl.display_realized.load(.monotonic)) return .disarm;
            if (action == .release) {
                impl.releaseGpuResources();
                self.maybeArmGpuIdleTimer();
            } else {
                impl.cleanupIdleGpuResources();
            }
        },
        .context => {
            impl.draw_mutex.lockUncancelable(global.io());
            defer impl.draw_mutex.unlock(global.io());

            if (impl.gpu_idle != .context) return .disarm;
            impl.releaseHiddenContext();
        },
    }
    return .disarm;
}

fn wakeupCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in wakeup err={}", .{err});
        return .rearm;
    };

    const t = self_.?;

    // History reflow doesn't depend on rendering or surface visibility.
    t.history_reflow.wake(t);

    // The timer renders everything published until then.
    if (t.pace_c.state() == .active or t.delayRender()) {
        t.drainMailbox() catch |err|
            log.err("error draining mailbox err={}", .{err});

        // Resources of an unrealized display must be released right away.
        if (t.renderer.display_realized.load(.monotonic)) return .rearm;
    }

    t.render();
    return .rearm;
}

/// Start the timer for the next render if it should not happen yet.
fn delayRender(self: *Thread) bool {
    if (!self.renderer.display_realized.load(.monotonic)) return false;
    const delay = self.renderer.pacer.delay(rendererpkg.Renderer.monotonicNow());
    const delay_ms = delay / std.time.ns_per_ms;
    if (delay_ms == 0) return false;
    self.pace_h.run(
        &self.loop,
        &self.pace_c,
        delay_ms,
        Thread,
        self,
        paceTimerCallback,
    );
    return true;
}

fn paceTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    // Nothing cancels this timer, and output waits for it regardless.
    _ = r catch |err| log.warn("error in pace timer err={}", .{err});
    self_.?.render();
    return .disarm;
}

fn render(t: *Thread) void {
    // Clear before draining so a publication either precedes this snapshot
    // or requests another wake, including when a forced wake got here first.
    t.state.render_wake.begin();

    // When we wake up, we check the mailbox. Mailbox producers should
    // wake up our thread after publishing.
    t.drainMailbox() catch |err|
        log.err("error draining mailbox err={}", .{err});

    // Render immediately
    _ = renderCallback(t, undefined, undefined, {});

    // PageList mutations maintain their own compression dirty state. Checking
    // it here covers output, resize, and viewport scrolling uniformly.
    t.compression.wake(t);
}

fn drawNowCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch |err| {
        log.err("error in draw now err={}", .{err});
        return .rearm;
    };

    // Draw immediately
    const t = self_.?;
    t.drawFrame(true);

    return .rearm;
}

fn renderCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wakeup is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("render callback fired without data set", .{});
        return .disarm;
    };

    // If the display is now unrealized, release GPU resources now
    // we're on the render thread, and do not try to update and draw
    // this frame.
    if (!t.renderer.display_realized.load(.monotonic)) {
        t.renderer.draw_mutex.lockUncancelable(global.io());
        defer t.renderer.draw_mutex.unlock(global.io());

        if (!t.renderer.display_realized.load(.monotonic)) {
            t.stopCursorTimer();
            t.renderer.releaseGpuResources();
            if (comptime supports_idle_release) t.maybeArmGpuIdleTimer();
            return .disarm;
        }
    }

    // If we're not visible there's no point spending CPU rebuilding cells —
    // we'll catch up when the .visible mailbox message flips us back on.
    // Kitty graphics animations pause with us and resume on visibility.
    if (!t.flags.visible) {
        t.stopCursorTimer();
        if (comptime supports_idle_release) t.maybeArmGpuIdleTimer();
        return .disarm;
    }

    // Update our frame data
    t.renderer.pacer.begin(rendererpkg.Renderer.monotonicNow());
    t.renderer.updateFrame(
        t.state,
        t.flags.cursor_blink_visible,
    ) catch |err|
        log.warn("error rendering err={}", .{err});

    const cursor = &t.renderer.terminal_state.cursor;
    if (!t.renderer.synchronized_output and t.cursor_blink_end != null and shouldBlink(
        t.flags.visible,
        t.flags.focused,
        cursor,
        t.renderer.preedit_position != null,
    )) {
        if (t.cursor_deadline == null) {
            t.cursor_deadline = cursorDeadline(.now(global.io(), .awake));
        }
        t.armCursorTimer();
    } else {
        t.stopCursorTimer();
    }

    // Draw
    t.drawFrame(false);

    // Schedule the next animation wake, if the renderer needs one.
    t.armAnimationTimer();

    return .disarm;
}

/// Schedule the animation timer for the renderer's next animation
/// wake, if it needs one.
///
/// This is called after every frame update or animation draw and
/// whenever the wake inputs change (focus, config, visibility
/// regain). Resetting a pending timer is always safe: every call
/// recomputes the wake, so the deadline only ever moves toward the
/// actual next wake.
fn armAnimationTimer(self: *Thread) void {
    if (!self.flags.visible) return;
    const wake = self.renderer.animationWake() orelse return;
    self.animation_wake = wake.kind;
    self.render_h.reset(
        &self.loop,
        &self.render_c,
        &self.render_c_cancel,
        wake.delay_ms,
        Thread,
        self,
        animationTimerCallback,
    );
}

fn animationTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    _ = r catch |err| switch (err) {
        // Sent when a scheduled animation wake is superseded by a
        // newer one (Timer.reset cancels the pending run). Nothing to
        // do; the replacement timer carries on.
        error.Canceled => return .disarm,
        else => unreachable,
    };
    const t: *Thread = self_ orelse {
        // This shouldn't happen so we log it.
        log.warn("animation callback fired without data set", .{});
        return .disarm;
    };

    // Animations pause entirely while we're invisible; the .visible
    // mailbox message re-arms us when we can be seen again.
    if (!t.flags.visible) return .disarm;

    switch (t.animation_wake) {
        // Frame data must be updated (a Kitty animation frame is
        // due). renderCallback updates, draws, and re-arms us.
        .update => return renderCallback(
            t,
            undefined,
            undefined,
            {},
        ),

        // A redraw alone suffices (custom shader time uniform).
        // Draw calls don't update from the terminal state so they
        // are much cheaper than a frame update.
        .draw => {
            t.renderer.pacer.begin(rendererpkg.Renderer.monotonicNow());
            t.drawFrame(false);
            t.armAnimationTimer();
            return .disarm;
        },
    }
}

fn shouldBlink(
    visible: bool,
    focused: bool,
    cursor: *const terminalpkg.RenderState.Cursor,
    preedit: bool,
) bool {
    return visible and focused and cursor.viewport != null and
        cursor.visible and cursor.blinking and !preedit and !cursor.password_input;
}

fn cursorDeadline(now: std.Io.Timestamp) std.Io.Timestamp {
    return now.addDuration(.fromMilliseconds(@intCast(cursorBlinkInterval())));
}

fn resetCursorPhase(self: *Thread) void {
    const now: std.Io.Timestamp = .now(global.io(), .awake);
    self.flags.cursor_blink_visible = true;
    self.cursor_blink_end = now.addDuration(.fromMilliseconds(CURSOR_BLINK_TIMEOUT));
    if (self.cursor_deadline != null) self.cursor_deadline = cursorDeadline(now);
}

fn armCursorTimer(self: *Thread) void {
    const deadline = self.cursor_deadline orelse return;
    if (self.cursor_c.state() == .active or self.cursor_c_cancel.state() == .active) return;

    const now = std.Io.Timestamp.now(global.io(), .awake);
    const remaining = @max(0, now.durationTo(deadline).nanoseconds);
    self.cursor_h.run(
        &self.loop,
        &self.cursor_c,
        @intCast(@max(1, @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms))),
        Thread,
        self,
        cursorTimerCallback,
    );
}

fn stopCursorTimer(self: *Thread) void {
    self.flags.cursor_blink_visible = true;
    if (self.cursor_deadline == null) return;
    self.cursor_deadline = null;
    if (self.cursor_c.state() == .active and self.cursor_c_cancel.state() == .dead) {
        self.cursor_h.cancel(
            &self.loop,
            &self.cursor_c,
            &self.cursor_c_cancel,
            Thread,
            self,
            cursorCancelCallback,
        );
    }
}

fn cursorTimerCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    const t = self_ orelse return .disarm;
    _ = r catch |err| switch (err) {
        error.Canceled => {
            t.armCursorTimer();
            return .disarm;
        },
        else => unreachable,
    };

    t.drainMailbox() catch |err|
        log.err("error draining mailbox err={}", .{err});

    const deadline = t.cursor_deadline orelse return .disarm;
    const now = std.Io.Timestamp.now(global.io(), .awake);
    if (now.nanoseconds < deadline.nanoseconds) {
        // A reset may have moved the deadline past this completion.
        t.armCursorTimer();
        return .disarm;
    }

    // Only stop in the lit phase, so that stopping needs no extra frame.
    if (t.flags.cursor_blink_visible) {
        const end = t.cursor_blink_end orelse now;
        if (now.nanoseconds >= end.nanoseconds) {
            t.cursor_blink_end = null;
            t.cursor_deadline = null;
            return .disarm;
        }
    }

    t.flags.cursor_blink_visible = !t.flags.cursor_blink_visible;
    t.cursor_deadline = cursorDeadline(now);
    return renderCallback(t, undefined, undefined, {});
}

fn cursorCancelCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.CancelError!void,
) xev.CallbackAction {
    // This makes it easier to work across platforms where different platforms
    // support different sets of errors, so we just unify it.
    const CancelError = xev.Timer.CancelError || error{
        Canceled,
        NotFound,
        Unexpected,
    };

    _ = r catch |err| switch (@as(CancelError, @errorCast(err))) {
        error.Canceled => {}, // success
        error.NotFound => {}, // completed before it could cancel
        else => {
            log.warn("error in cursor cancel callback err={}", .{err});
            unreachable;
        },
    };

    if (self_) |self| self.armCursorTimer();
    return .disarm;
}

// fn prepFrameCallback(h: *libuv.Prepare) void {
//     _ = h;
//
//     tracy.frameMark();
// }

fn stopCallback(
    self_: ?*Thread,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Async.WaitError!void,
) xev.CallbackAction {
    _ = r catch unreachable;
    self_.?.loop.stop();
    return .disarm;
}

/// Returns the interval for the blinking cursor in milliseconds.
fn cursorBlinkInterval() u64 {
    if (std.valgrind.runningOnValgrind() > 0) {
        // If we're running under Valgrind, the cursor blink adds enough
        // churn that it makes some stalls annoying unless you're on a
        // super powerful computer, so we delay it.
        //
        // This is a hack, we should change some of our cursor timer
        // logic to be more efficient:
        // https://github.com/ghostty-org/ghostty/issues/8003
        return CURSOR_BLINK_INTERVAL * 5;
    }

    return CURSOR_BLINK_INTERVAL;
}

test "GPU idle timer releases, cleans up once, and defers cleanup after a redraw" {
    const ms = std.time.ns_per_ms;
    const interval = GPU_IDLE_INTERVAL_MS * ms;
    const initial_draw = 100 * ms;
    const initial_expiry = initial_draw + interval;
    const cursor_draw = initial_draw + CURSOR_BLINK_INTERVAL * ms;
    const release_at = cursor_draw + interval;
    const drawn: rendererpkg.Renderer.GpuIdle = .{ .release = cursor_draw };
    try std.testing.expectEqual(GpuIdleAction{ .wait = CURSOR_BLINK_INTERVAL }, gpuIdleAction(drawn, initial_expiry));
    try std.testing.expectEqual(GpuIdleAction{ .wait = 1 }, gpuIdleAction(drawn, release_at - 1));
    try std.testing.expectEqual(@as(GpuIdleAction, .release), gpuIdleAction(drawn, release_at));

    const released: rendererpkg.Renderer.GpuIdle = .{ .cleanup = release_at };
    const cleanup_at = release_at + interval;
    try std.testing.expectEqual(GpuIdleAction{ .wait = GPU_IDLE_INTERVAL_MS }, gpuIdleAction(released, release_at));
    try std.testing.expectEqual(@as(GpuIdleAction, .cleanup), gpuIdleAction(released, cleanup_at));
    try std.testing.expectEqual(@as(GpuIdleAction, .none), gpuIdleAction(.none, cleanup_at + interval));

    const redrawn: rendererpkg.Renderer.GpuIdle = .{ .release = cleanup_at - 1 };
    try std.testing.expectEqual(GpuIdleAction{ .wait = GPU_IDLE_INTERVAL_MS }, gpuIdleAction(redrawn, cleanup_at));
    try std.testing.expectEqual(@as(GpuIdleAction, .release), gpuIdleAction(redrawn, cleanup_at - 1 + interval));

    const hidden_at = cleanup_at + 100 * ms;
    const hidden: rendererpkg.Renderer.GpuIdle = .{ .context = hidden_at };
    const hidden_interval = HIDDEN_CONTEXT_RELEASE_MS * ms;
    try std.testing.expectEqual(GpuIdleAction{ .wait = HIDDEN_CONTEXT_RELEASE_MS }, gpuIdleAction(hidden, hidden_at));
    try std.testing.expectEqual(GpuIdleAction{ .wait = 1 }, gpuIdleAction(hidden, hidden_at + hidden_interval - 1));
    try std.testing.expectEqual(@as(GpuIdleAction, .context), gpuIdleAction(hidden, hidden_at + hidden_interval));
}

test "cursor timer runs only when blink can change the frame" {
    const testing = std.testing;
    var state: terminalpkg.RenderState = .empty;
    state.cursor.viewport = .{ .x = 0, .y = 0, .wide_tail = false };
    state.cursor.visible = true;
    state.cursor.blinking = true;
    try testing.expect(shouldBlink(true, true, &state.cursor, false));
    try testing.expect(!shouldBlink(false, true, &state.cursor, false));
    try testing.expect(!shouldBlink(true, false, &state.cursor, false));
    try testing.expect(!shouldBlink(true, true, &state.cursor, true));

    state.cursor.password_input = true;
    try testing.expect(!shouldBlink(true, true, &state.cursor, false));
    state.cursor.password_input = false;
    state.cursor.blinking = false;
    try testing.expect(!shouldBlink(true, true, &state.cursor, false));
    state.cursor.blinking = true;
    state.cursor.visible = false;
    try testing.expect(!shouldBlink(true, true, &state.cursor, false));
    state.cursor.visible = true;
    state.cursor.viewport = null;
    try testing.expect(!shouldBlink(true, true, &state.cursor, false));
}

const HistoryReflow = struct {
    const ms = std.time.ns_per_ms;
    const quiet_ms = 100;
    const retry_ms = 10;

    timer: xev.Timer,
    completion: xev.Completion = .{},
    timing: Timing = .{},

    const Timing = struct {
        revision: ?u64 = null,
        ready_at: i96 = 0,

        fn observe(self: *Timing, revision: ?u64, now: i96) void {
            if (self.revision == revision) return;
            self.revision = revision;
            self.ready_at = now + quiet_ms * ms;
        }

        fn delay(self: *const Timing, now: i96) ?u64 {
            if (self.revision == null) return null;
            return @intCast(@divTrunc(@max(0, self.ready_at - now) + ms - 1, ms));
        }
    };

    fn nowNs() i96 {
        return std.Io.Timestamp.now(global.io(), .awake).nanoseconds;
    }

    fn schedule(self: *HistoryReflow, thread: *Thread, delay_ms: u64) void {
        self.timer.run(
            &thread.loop,
            &self.completion,
            delay_ms,
            Thread,
            thread,
            timerCallback,
        );
    }

    fn wake(self: *HistoryReflow, thread: *Thread) void {
        const armed = self.completion.state() == .active;
        const state = thread.state;
        if (!state.mutex.tryLock()) {
            if (!armed) self.schedule(thread, retry_ms);
            return;
        }
        const revision = state.terminal.historyReflowRevision();
        state.mutex.unlock(global.io());

        const now = nowNs();
        self.timing.observe(revision, now);
        if (!armed) {
            if (self.timing.delay(now)) |delay| self.schedule(thread, @max(delay, 1));
        }
    }

    fn timerCallback(
        thread_: ?*Thread,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = result catch |err| switch (err) {
            error.Canceled => return .disarm,
            else => {
                log.warn("error in history reflow timer err={}", .{err});
                return .disarm;
            },
        };

        const thread = thread_ orelse return .disarm;
        const self = &thread.history_reflow;
        if (self.step(thread)) |delay| self.schedule(thread, delay);
        return .disarm;
    }

    fn step(self: *HistoryReflow, thread: *Thread) ?u64 {
        const state = thread.state;
        {
            if (!state.mutex.tryLock()) return retry_ms;
            defer state.mutex.unlock(global.io());

            const start = nowNs();
            const was_pending = self.timing.revision != null;
            self.timing.observe(state.terminal.historyReflowRevision(), start);
            if (self.timing.delay(start)) |delay| {
                if (delay != 0) return delay;

                while (state.terminal.reflowHistory()) {
                    if (nowNs() - start >= ms) return 1;
                }
                self.timing.observe(null, start);
            } else if (!was_pending) return null;
        }

        // Attaching history can change the scrollbar without changing cells.
        thread.wakeup.notify() catch |err|
            log.warn("error waking renderer after history reflow err={}", .{err});
        return null;
    }
};

test "renderer history reflow waits for the final resize" {
    const testing = std.testing;
    const ms = HistoryReflow.ms;
    var timing: HistoryReflow.Timing = .{};
    try testing.expectEqual(null, timing.delay(0));

    timing.observe(1, 0);
    try testing.expectEqual(@as(?u64, 1), timing.delay(99 * ms + 1));
    timing.observe(2, 99 * ms);
    timing.observe(2, 150 * ms);
    try testing.expectEqual(@as(?u64, 49), timing.delay(150 * ms));
    try testing.expectEqual(@as(?u64, 0), timing.delay(199 * ms));
    timing.observe(null, 200 * ms);
    try testing.expectEqual(null, timing.delay(200 * ms));
}

/// Schedules incremental terminal compression without waiting for the lock.
const Compression = struct {
    const Activity = terminalpkg.Terminal.ScrollbackCompressionActivity;
    const idle_interval = 250;
    const step_interval = 1;
    const lock_retry_interval = 50;

    timer: xev.Timer,
    completion: xev.Completion = .{},
    activity: ?Activity = null,
    timing: Timing = .{},
    pending: bool = false,

    const Timing = struct {
        const ms = std.time.ns_per_ms;
        const live_max_wait = 1000 * ms;
        const live_min_spacing = 25 * ms;
        const live_tail_spacing = 250 * ms;
        const viewport_spacing = 1000 * ms;
        const live_rest_ratio = 49;

        first: ?i96 = null,
        last: i96 = 0,
        live_after: i96 = 0,
        viewport_after: i96 = 0,
        live_done: bool = false,

        const Decision = union(enum) { wait: u64, idle, live };

        fn noteActivity(self: *Timing, now: i96, viewport_moved: bool) void {
            if (self.first == null) self.first = now;
            self.last = now;
            self.live_done = false;
            if (viewport_moved) self.viewport_after = now + viewport_spacing;
        }

        fn decision(self: *const Timing, now: i96) Decision {
            const first = self.first orelse return .idle;
            const idle_at = self.last + idle_interval * ms;
            if (now >= idle_at) return .idle;

            // A burst cannot extend its initial live deadline. Viewport
            // movement and the time spent in live steps can delay later work.
            const live_at = @max(first + live_max_wait, self.live_after, self.viewport_after);
            if (!self.live_done and now >= live_at) return .live;
            const deadline = if (self.live_done) idle_at else @min(idle_at, live_at);
            return .{ .wait = @intCast(@divTrunc(deadline - now + ms - 1, ms)) };
        }

        fn finishLive(self: *Timing, start: i96, end: i96, more: bool) void {
            // Rest for at least 49 times the cost of the step to limit the
            // live duty cycle to 2%. Near the tail, poll less often.
            const spacing: i96 = if (more) live_min_spacing else live_tail_spacing;
            self.live_after = end + @max(spacing, (end - start) * live_rest_ratio);
            self.live_done = !more;
        }
    };

    fn init() !Compression {
        return .{ .timer = try xev.Timer.init() };
    }

    fn deinit(self: *Compression) void {
        self.timer.deinit();
    }

    fn nowNs() i96 {
        return std.Io.Timestamp.now(global.io(), .awake).nanoseconds;
    }

    fn observe(self: *Compression, activity: ?Activity, now: ?i96) void {
        const current = activity orelse {
            if (self.activity != null) self.timing = .{};
            self.activity = null;
            self.pending = false;
            return;
        };
        const moved = if (self.activity) |previous| moved: {
            if (current.pages == previous.pages and current.viewport == previous.viewport) return;
            break :moved current.viewport != previous.viewport;
        } else false;
        self.activity = current;
        self.pending = true;
        self.timing.noteActivity(now orelse nowNs(), moved);
    }

    fn wake(self: *Compression, thread: *Thread) void {
        if (comptime !terminalpkg.compression_enabled) return;
        if (!thread.config.scrollback_compression) return;

        // Only terminal activity can change the idle deadline. Frequent
        // inspector wakes and lock contention must not postpone an armed timer.
        const armed = self.completion.state() == .active;
        if (thread.state.mutex.tryLock()) {
            const activity = thread.state.terminal.scrollbackCompressionActivity();
            thread.state.mutex.unlock(global.io());
            self.observe(activity, null);
            if (!self.pending or armed) return;
        } else {
            if (armed) return;
            // Parsing may be active. Probe once and use this as the start of
            // the burst if the timer subsequently sees changed activity.
            if (self.timing.first == null) self.timing.first = nowNs();
        }

        self.schedule(thread, idle_interval);
    }

    fn schedule(self: *Compression, thread: *Thread, delay_ms: u64) void {
        self.timer.run(
            &thread.loop,
            &self.completion,
            delay_ms,
            Thread,
            thread,
            timerCallback,
        );
    }

    fn timerCallback(
        thread_: ?*Thread,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        _ = result catch |err| switch (err) {
            error.Canceled => return .disarm,
            else => {
                log.warn("error in compression timer err={}", .{err});
                return .disarm;
            },
        };

        const thread = thread_ orelse return .disarm;
        const self = &thread.compression;

        if (self.step(thread)) |delay| self.schedule(thread, delay);
        return .disarm;
    }

    /// Try one bounded step without waiting for the terminal lock. The return
    /// value is the delay before another attempt, or null when work is done.
    fn step(self: *Compression, thread: *Thread) ?u64 {
        if (!thread.config.scrollback_compression) return null;

        const state = thread.state;
        const start = nowNs();
        const work: struct { live: bool, more: bool } = work: {
            if (!state.mutex.tryLock()) return lock_retry_interval;
            defer state.mutex.unlock(global.io());

            self.observe(state.terminal.scrollbackCompressionActivity(), start);
            if (!self.pending) {
                self.timing.first = null;
                return null;
            }

            break :work switch (self.timing.decision(start)) {
                .wait => |delay| return delay,
                .idle => .{
                    .live = false,
                    .more = state.terminal.compress(.incremental) == .pending,
                },
                .live => .{
                    .live = true,
                    .more = state.terminal.compressLiveScrollback(),
                },
            };
        };

        if (!work.live) {
            self.timing.first = null;
            self.pending = work.more;
            return if (work.more) step_interval else null;
        }

        const end = nowNs();
        self.timing.finishLive(start, end, work.more);
        return switch (self.timing.decision(end)) {
            .wait => |delay| delay,
            .idle => step_interval,
            .live => unreachable,
        };
    }
};

test "renderer compression timing bounds continuous output and resumes idle steps" {
    const testing = std.testing;
    const Timing = Compression.Timing;
    const ms = Timing.ms;
    var timing: Timing = .{};

    timing.noteActivity(0, false);
    for (1..20) |tick| timing.noteActivity(@as(i96, @intCast(tick)) * 50 * ms, false);
    try testing.expectEqual(Timing.Decision{ .wait = 50 }, timing.decision(950 * ms));
    try testing.expectEqual(@as(Timing.Decision, .live), timing.decision(1000 * ms));

    timing.finishLive(1000 * ms, 1002 * ms, true);
    timing.noteActivity(1050 * ms, false);
    try testing.expectEqual(Timing.Decision{ .wait = 50 }, timing.decision(1050 * ms));
    try testing.expectEqual(@as(Timing.Decision, .live), timing.decision(1100 * ms));

    timing.finishLive(1100 * ms, 1101 * ms, false);
    try testing.expectEqual(Timing.Decision{ .wait = 199 }, timing.decision(1101 * ms));
    try testing.expectEqual(@as(Timing.Decision, .idle), timing.decision(1300 * ms));
}

test "renderer compression timing delays live work after viewport movement only" {
    const testing = std.testing;
    const Timing = Compression.Timing;
    const ms = Timing.ms;
    var timing: Timing = .{};
    timing.noteActivity(0, false);
    timing.noteActivity(950 * ms, true);

    try testing.expectEqual(Timing.Decision{ .wait = 200 }, timing.decision(1000 * ms));
    try testing.expectEqual(@as(Timing.Decision, .idle), timing.decision(1200 * ms));
    for (12..20) |tick| timing.noteActivity(@as(i96, @intCast(tick)) * 100 * ms, false);
    try testing.expectEqual(@as(Timing.Decision, .live), timing.decision(1950 * ms));
}
