const std = @import("std");
const builtin = @import("builtin");
const global = @import("../global.zig");
const xev = global.xev;
const wuffs = @import("wuffs");
const apprt = @import("../apprt.zig");
const configpkg = @import("../config.zig");
const font = @import("../font/main.zig");
const inputpkg = @import("../input.zig");
const os = @import("../os/main.zig");
const terminal = @import("../terminal/main.zig");
const renderer = @import("../renderer.zig");
const math = @import("../math.zig");
const Surface = @import("../Surface.zig");
const link = @import("link.zig");
const FramePacer = @import("FramePacer.zig");
const cellpkg = @import("cell.zig");
const Damage = @import("Dmabuf.zig").Damage;
const noMinContrast = cellpkg.noMinContrast;
const constraintWidth = cellpkg.constraintWidth;
const isCovering = cellpkg.isCovering;
const rowNeverExtendBg = @import("row.zig").neverExtendBg;
const Overlay = @import("Overlay.zig");
const imagepkg = @import("image.zig");
const ImageState = imagepkg.State;
const shadertoy = @import("shadertoy.zig");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Terminal = terminal.Terminal;
const Health = renderer.Health;
const compat_file = @import("../lib/compat/file.zig");

const getConstraint = @import("../font/nerd_font_attributes.zig").getConstraint;

extern "c" fn malloc_trim(pad: usize) c_int;

const FileType = @import("../file_type.zig").FileType;

const macos = switch (builtin.target.os.tag) {
    .macos => @import("macos"),
    else => void,
};

/// The display link used to pace drawing to the display's refresh
/// rate. Only macOS has one. Everywhere else this is void and the
/// display link code paths compile away.
const DisplayLink = switch (builtin.target.os.tag) {
    .macos => @import("DisplayLink.zig"),
    else => void,
};

const log = std.log.scoped(.generic_renderer);

fn invalidatePosition(
    dirty: []bool,
    before: ?terminal.Coordinate,
    after: ?terminal.Coordinate,
    content_changed: bool,
) void {
    if (!content_changed and std.meta.eql(before, after)) return;
    for ([_]?terminal.Coordinate{ before, after }) |position| {
        if (position) |p| {
            if (p.y < dirty.len) dirty[p.y] = true;
        }
    }
}

fn shiftedPosition(
    position: terminal.Coordinate,
    shift: isize,
    rows: usize,
) ?terminal.Coordinate {
    const y = @as(isize, @intCast(position.y)) + shift;
    if (y < 0 or @as(usize, @intCast(y)) >= rows) return null;
    return .{ .x = position.x, .y = @intCast(y) };
}

fn invalidateLinks(
    dirty: []bool,
    old: *const terminal.RenderState.CellSet,
    new: *const terminal.RenderState.CellSet,
    shift: isize,
) void {
    for (old.keys()) |position| {
        const moved = shiftedPosition(position, shift, dirty.len) orelse continue;
        if (!dirty[moved.y] and !new.contains(moved)) dirty[moved.y] = true;
    }
    for (new.keys()) |position| {
        if (position.y >= dirty.len or dirty[position.y]) continue;
        const before = shiftedPosition(position, -shift, dirty.len);
        if (before == null or !old.contains(before.?)) dirty[position.y] = true;
    }
}

test "cursor shaping and preedit invalidate only their old and new rows" {
    const testing = std.testing;
    const a: terminal.Coordinate = .{ .x = 1, .y = 1 };
    const b: terminal.Coordinate = .{ .x = 2, .y = 1 };
    const c: terminal.Coordinate = .{ .x = 2, .y = 3 };

    var dirty = @as([5]bool, @splat(false));
    invalidatePosition(&dirty, a, a, false);
    try testing.expectEqual([_]bool{ false, false, false, false, false }, dirty);

    invalidatePosition(&dirty, a, b, false);
    try testing.expectEqual([_]bool{ false, true, false, false, false }, dirty);

    dirty = @splat(false);
    invalidatePosition(&dirty, a, c, false);
    try testing.expectEqual([_]bool{ false, true, false, true, false }, dirty);

    dirty = @splat(false);
    invalidatePosition(&dirty, c, c, true);
    try testing.expectEqual([_]bool{ false, false, false, true, false }, dirty);

    dirty = @splat(false);
    invalidatePosition(&dirty, c, null, false);
    try testing.expectEqual([_]bool{ false, false, false, true, false }, dirty);
}

test "link invalidation compares cells independently of traversal order" {
    const testing = std.testing;
    var old: terminal.RenderState.CellSet = .empty;
    defer old.deinit(testing.allocator);
    var new: terminal.RenderState.CellSet = .empty;
    defer new.deinit(testing.allocator);

    const a: terminal.Coordinate = .{ .x = 0, .y = 0 };
    const b: terminal.Coordinate = .{ .x = 1, .y = 1 };
    const c: terminal.Coordinate = .{ .x = 2, .y = 2 };
    const d: terminal.Coordinate = .{ .x = 3, .y = 3 };
    for ([_]terminal.Coordinate{ a, b, c }) |p| try old.put(testing.allocator, p, {});
    for ([_]terminal.Coordinate{ c, b, d }) |p| try new.put(testing.allocator, p, {});

    var dirty = @as([4]bool, @splat(false));
    invalidateLinks(&dirty, &old, &new, 0);
    try testing.expectEqual([_]bool{ true, false, false, true }, dirty);

    new.clearRetainingCapacity();
    try new.put(testing.allocator, .{ .x = b.x, .y = 0 }, {});
    try new.put(testing.allocator, d, {});
    dirty = @splat(false);
    invalidateLinks(&dirty, &old, &new, -1);
    try testing.expectEqual([_]bool{ false, true, false, true }, dirty);
}

test "occlusion blocks hidden draws and requests a fresh present of unchanged cells on show" {
    // Drawing notifies the app, which has no event loop without a runtime.
    if (comptime apprt.runtime == apprt.none) return error.SkipZigTest;

    const testing = std.testing;
    const Impl = renderer.Renderer;

    // The surface can be hidden after its GPU resources have already been
    // released by the idle timer. Neither hidden draw may need a context.
    var impl: Impl = undefined;
    impl.draw_mutex = .init;
    impl.visible = true;
    impl.display_realized = .init(true);
    impl.display_link = if (DisplayLink == void) {} else null;
    impl.config.vsync = false;
    impl.latest_frame = .{};
    impl.swap_chain = null;
    impl.shaders = .uninit;
    impl.images = .empty;
    impl.bg_image = null;
    impl.frame_dirty = true;
    impl.scrollbar_dirty = .init(false);
    if (comptime @hasDecl(Impl.API, "releaseDrawTarget")) impl.api.draw_target = null;
    if (comptime @hasDecl(Impl.API, "supports_context_release")) impl.context_released = false;
    impl.has_custom_shaders = false;

    impl.setVisible(false);
    try impl.drawFrame(false);
    try impl.drawFrame(true);
    try testing.expect(impl.swap_chain == null);

    // No update to the cells is needed, including if the terminal has
    // paused updates during synchronized output.
    impl.frame_dirty = false;
    impl.reinitialize_shaders = false;
    impl.has_custom_shaders = false;
    impl.health = .init(.healthy);
    impl.presentation_health = .init(.healthy);
    impl.drawn_presentation_health = .healthy;
    impl.synchronized_output = true;
    impl.setVisible(true);
    try testing.expect(impl.needsDraw());
}

test "an idle renderer does not redraw unchanged pixels to recreate its swap chain" {
    var impl: renderer.Renderer = undefined;
    impl.swap_chain = null;
    impl.frame_dirty = false;
    impl.reinitialize_shaders = false;
    impl.has_custom_shaders = false;
    impl.health = .init(.healthy);
    impl.presentation_health = .init(.healthy);
    impl.drawn_presentation_health = .healthy;

    try std.testing.expect(!impl.needsDraw());
    impl.frame_dirty = true;
    try std.testing.expect(impl.needsDraw());
}

/// Create a renderer type with the provided graphics API wrapper.
///
/// The graphics API wrapper must provide the interface outlined below.
/// Specific details for the interfaces are documented on the existing
/// implementations (`Metal` and `OpenGL`).
///
/// Hierarchy of graphics abstractions:
///
/// [ GraphicsAPI ] - Responsible for configuring the runtime surface
///    |     |        and providing render `Target`s that draw to it,
///    |     |        as well as `Frame`s and `Pipeline`s.
///    |     V
///    | [ Target ] - Represents an abstract target for rendering, which
///    |              could be a surface directly but is also used as an
///    |              abstraction for off-screen frame buffers.
///    V
/// [ Frame ] - Represents the context for drawing a given frame,
///    |        provides `RenderPass`es for issuing draw commands
///    |        to, and reports the frame health when complete.
///    V
/// [ RenderPass ] - Represents a render pass in a frame, consisting of
///   :              one or more `Step`s applied to the same target(s),
/// [ Step ] - - - - each describing the input buffers and textures and
///   :              the vertex/fragment functions and geometry to use.
///   :_ _ _ _ _ _ _ _ _ _/
///   v
/// [ Pipeline ] - Describes a vertex and fragment function to be used
///                for a `Step`; the `GraphicsAPI` is responsible for
///                these and they should be constructed and cached
///                ahead of time.
///
/// [ Buffer ] - An abstraction over a GPU buffer.
///
/// [ Texture ] - An abstraction over a GPU texture.
///
/// [ ExportedFrame ] - A finished frame ready to be consumed by the apprt
///                     in case that the frame needs to be composited with
///                     UI elements by the graphical toolkit manually.
///
pub fn Renderer(comptime GraphicsAPI: type) type {
    return struct {
        const Self = @This();

        pub const API = GraphicsAPI;
        pub const supports_idle_release = @hasDecl(GraphicsAPI, "supports_idle_release");
        pub const supports_context_release = @hasDecl(GraphicsAPI, "supports_context_release");

        pub const GpuIdle = union(enum) {
            none,
            release: u64,
            cleanup: u64,
            /// Hidden since this timestamp; release the graphics context
            /// after the hidden-context timeout.
            context: u64,
        };

        pub const ExportedFrame = if (@hasDecl(GraphicsAPI, "ExportedFrame")) GraphicsAPI.ExportedFrame else void;

        /// Whether +Y is down in the coordinate space of exported
        /// frames. Apprts use this to orient frames when presenting.
        pub const custom_shader_y_is_down = GraphicsAPI.custom_shader_y_is_down;

        const Target = GraphicsAPI.Target;
        const Buffer = GraphicsAPI.Buffer;
        const Sampler = GraphicsAPI.Sampler;
        const Texture = GraphicsAPI.Texture;
        const RenderPass = GraphicsAPI.RenderPass;
        const row_damage_enabled = @hasDecl(GraphicsAPI, "setViewport");

        const shaderpkg = GraphicsAPI.shaders;
        const Shaders = shaderpkg.Shaders;

        /// Allocator that can be used
        alloc: std.mem.Allocator,

        /// This mutex must be held whenever any state used in `drawFrame` is
        /// being modified, and also when it's being accessed in `drawFrame`.
        draw_mutex: std.Io.Mutex = .init,

        /// The configuration we need derived from the main config.
        config: DerivedConfig,

        /// The mailbox for communicating with the window.
        surface_mailbox: apprt.surface.Mailbox,

        /// The latest exported frame ready to be consumed by an apprt
        /// who needs to manually composite the frame with UI elements.
        /// Previously exported frames are released when a new frame is
        /// exported and pushed onto the queue.
        ///
        /// Unused if the renderer does not need to export frames to
        /// present its rendered frame.
        latest_frame: LatestFrame = .{},

        /// Decides when the render thread draws.
        pacer: FramePacer = .{},

        /// Current font metrics defining our grid.
        grid_metrics: font.Metrics,

        /// The size of everything.
        size: renderer.Size,

        /// True if the window is focused
        focused: bool,

        /// True if the window is visible.
        visible: bool,

        /// Flag to indicate that our focus state changed for custom
        /// shaders to update their state.
        custom_shader_focused_changed: bool = false,

        /// The most recent scrollbar state. We use this as a cache to
        /// determine if we need to notify the apprt that there was a
        /// scrollbar change.
        scrollbar: terminal.Scrollbar,
        scrollbar_dirty: std.atomic.Value(bool) = .init(false),

        /// A nonvisual accessibility change that has not reached the app queue.
        accessibility_dirty: bool = false,

        /// Tracks the last bottom-right pin of the screen to detect new output.
        /// When the final line changes (node or y differs), new content was added.
        /// Used for scroll-to-bottom on output feature.
        last_bottom_node: ?usize,
        last_bottom_y: terminal.size.CellCountInt,

        /// The most recent viewport matches so that we can render search
        /// matches in the visible frame. This is provided asynchronously
        /// from the search thread so we have the dirty flag to also note
        /// if we need to rebuild our cells to include search highlights.
        ///
        /// Note that the selections MAY BE INVALID (point to PageList nodes
        /// that do not exist anymore). These must be validated prior to use.
        search_matches: ?renderer.Message.SearchMatches,
        search_selected_match: ?renderer.Message.SearchMatch,
        search_matches_dirty: bool,

        /// Retained rows and cursor of the frame to draw.
        cells: cellpkg.Contents,
        frame_dirty: bool = false,

        cursor_descriptor: ?CursorDescriptor = null,
        cursor_position: ?terminal.Coordinate = null,
        preedit_position: ?terminal.Coordinate = null,
        preedit_text: std.ArrayList(renderer.State.Preedit.Codepoint) = .empty,
        links: terminal.RenderState.CellSet = .empty,
        link_mouse: ?renderer.State.Mouse = null,
        link_cache: link.Cache = .{},

        /// A held terminal is not a source of new cells or animation frames.
        synchronized_output: bool = false,

        /// The current GPU uniform values.
        uniforms: shaderpkg.Uniforms,

        /// Custom shader uniform values.
        custom_shader_uniforms: shadertoy.Uniforms,

        /// Timestamp we rendered out first frame.
        ///
        /// This is used when updating custom shader uniforms.
        first_frame_time: ?std.Io.Timestamp = null,

        /// Timestamp when we rendered out more recent frame.
        ///
        /// This is used when updating custom shader uniforms.
        last_frame_time: ?std.Io.Timestamp = null,

        /// The font structures.
        font_grid: *font.SharedGrid,
        font_shaper: font.Shaper,
        font_shaper_cache: font.ShaperCache,
        font_lookup_cache: font.SharedGrid.LocalCache = .{},

        /// The images that we may render.
        images: ImageState = .empty,

        /// Background image, if we have one.
        bg_image: ?imagepkg.Image = null,
        /// Set whenever the background image changes, signalling
        /// that the new background image needs to be uploaded to
        /// the GPU.
        ///
        /// This is initialized as true so that we load the image
        /// on renderer initialization, not just on config change.
        bg_image_changed: bool = true,
        /// Background image vertex buffer.
        bg_image_buffer: shaderpkg.BgImage,
        /// This value is used to force-update the swap chain copy
        /// of the background image buffer whenever we change it.
        bg_image_buffer_modified: usize = 0,

        /// Graphics API state.
        api: GraphicsAPI,

        /// The display link that paces drawing to the display's refresh
        /// rate. It is created lazily on the render thread the first
        /// time `syncDisplayLink` runs, and stays null if vsync is
        /// disabled or creation failed. This is void on platforms
        /// without a display link.
        ///
        /// The link is only ever started and stopped on the main thread.
        /// See `renderer/DisplayLink.zig` for why that matters.
        display_link: if (DisplayLink != void) ?*DisplayLink else void =
            if (DisplayLink != void) null else {},

        /// Health of the most recently completed frame.
        health: std.atomic.Value(Health) = .{ .raw = .healthy },

        /// Health of how well the apprt can present our frames.
        ///
        /// This is separate from `health` because a renderer
        /// can produce healthy frames that the apprt can't present.
        presentation_health: std.atomic.Value(Health) = .{ .raw = .healthy },
        drawn_presentation_health: Health = .healthy,

        /// True when the display allows GPU resource creation. The render
        /// thread owns the context even when the display becomes unrealized.
        /// Writes are protected by draw_mutex; the render loop may sample it.
        display_realized: std.atomic.Value(bool) = .init(true),

        /// Null until the first draw or after hiding, idling, or unrealizing.
        /// Rebuilt the next time new pixels need to be drawn.
        swap_chain: ?SwapChain,

        /// Renderer-thread state for the single GPU idle timer.
        gpu_idle: if (supports_idle_release) GpuIdle else void =
            if (supports_idle_release) .none else {},

        /// True when the graphics context was destroyed after this surface
        /// stayed hidden. All GPU objects are gone and must be rebuilt after
        /// the context is recreated.
        context_released: if (supports_context_release) bool else void =
            if (supports_context_release) false else {},

        /// This value is used to force-update swap chain targets in the
        /// event of a config change that requires it (such as blending mode).
        target_config_modified: usize = 0,

        /// If something happened that requires us to reinitialize our shaders,
        /// this is set to true so that we can do that whenever possible.
        reinitialize_shaders: bool = false,

        /// Whether or not we have custom shaders.
        has_custom_shaders: bool = false,

        /// Our shader pipelines.
        shaders: Shaders,

        /// The render state we update per loop.
        terminal_state: terminal.RenderState = .empty,

        /// The number of dirty snapshots since the last terminal state reset.
        /// Periodic resets limit the capacity retained after a large screen.
        terminal_state_frame_count: usize = 0,

        /// Our overlay state, if any.
        overlay: ?Overlay = null,
        overlay_features: OverlayFeatures = .{},
        overlay_dirty: bool = false,

        /// The base timestamp for the Kitty graphics animation clock.
        /// Animation frame timing is expressed as milliseconds since
        /// this instant. Set on the first frame update that observes
        /// Kitty images.
        kitty_animation_clock: ?std.Io.Timestamp = null,

        /// When the next Kitty animation frame is due, in
        /// milliseconds on the animation clock, from the most recent
        /// frame update. Null when no running animation needs a
        /// wakeup.
        kitty_animation_next_ms: ?u64 = null,

        const HighlightTag = enum(u8) {
            search_match,
            search_match_selected,
        };
        /// Swap chain which maintains multiple copies of the state needed to
        /// render a frame, so that we can start building the next frame while
        /// the previous frame is still being processed on the GPU.
        const SwapChain = struct {
            // The count of buffers we use for double/triple buffering.
            // If this is one then we don't do any double+ buffering at all.
            // This is comptime because there isn't a good reason to change
            // this at runtime and there is a lot of complexity to support it.
            const buf_count = GraphicsAPI.swap_chain_count;

            /// `buf_count` structs that can hold the
            /// data needed by the GPU to draw a frame.
            frames: [buf_count]FrameState,
            /// Index of the most recently used frame state struct.
            frame_index: std.math.IntFittingRange(0, buf_count) = 0,
            /// Semaphore that we wait on to make sure we have an available
            /// frame state struct so we can start working on a new frame.
            frame_sema: std.Io.Semaphore = .{ .permits = buf_count },

            /// Uniforms of the preceding simple draw, independent of the slot.
            damage_uniforms: if (row_damage_enabled) ?shaderpkg.Uniforms else void =
                if (row_damage_enabled) null else {},

            pub fn init(api: GraphicsAPI, custom_shaders: bool) !SwapChain {
                var result: SwapChain = .{ .frames = undefined };
                var initialized: usize = 0;
                errdefer for (result.frames[0..initialized]) |*frame| frame.deinit();

                // Initialize all of our frame state.
                for (&result.frames) |*frame| {
                    frame.* = try FrameState.init(api, custom_shaders);
                    initialized += 1;
                }

                return result;
            }

            pub fn deinit(self: *SwapChain) void {
                // Wait for all of our inflight draws to complete
                // so that we can cleanly deinit our GPU state.
                for (0..buf_count) |_| self.frame_sema.waitUncancelable(
                    global.io(),
                );
                for (&self.frames) |*frame| frame.deinit();
            }

            /// Get the next frame state to draw to. This will wait on the
            /// semaphore to ensure that the frame is available. This must
            /// always be paired with a call to releaseFrame.
            pub fn nextFrame(self: *SwapChain) *FrameState {
                self.frame_sema.waitUncancelable(global.io());
                self.frame_index = (self.frame_index + 1) % buf_count;
                return &self.frames[self.frame_index];
            }

            /// This should be called when the frame has completed drawing.
            pub fn releaseFrame(self: *SwapChain) void {
                self.frame_sema.post(global.io());
            }
        };

        /// State we need duplicated for every frame. Any state that could be
        /// in a data race between the GPU and CPU while a frame is being drawn
        /// should be in this struct.
        ///
        /// While a draw is in-process, we "lock" the state (via a semaphore)
        /// and prevent the CPU from updating the state until our graphics API
        /// reports that the frame is complete.
        ///
        /// This is used to implement double/triple buffering.
        const FrameState = struct {
            uniforms: UniformBuffer,
            cells: CellTextBuffer,
            cells_bg: CellBgBuffer,
            cells_revision: u64 = 0,
            fg_count: usize = 0,

            grayscale: Texture,
            grayscale_modified: ?usize = null,
            color: Texture,
            color_modified: ?usize = null,

            target: Target,
            /// See property of same name on Renderer for explanation.
            target_config_modified: usize = 0,

            /// Buffer with the vertex data for our background image.
            ///
            /// TODO: Make this an optional and only create it
            ///       if we actually have a background image.
            bg_image_buffer: BgImageBuffer,
            /// See property of same name on Renderer for explanation.
            bg_image_buffer_modified: usize = 0,

            /// Custom shader state, this is null if we have no custom shaders.
            custom_shader_state: ?CustomShaderState = null,

            const UniformBuffer = Buffer(shaderpkg.Uniforms);
            const CellBgBuffer = Buffer(shaderpkg.CellBg);
            const CellTextBuffer = Buffer(shaderpkg.CellText);
            const BgImageBuffer = Buffer(shaderpkg.BgImage);

            pub fn init(api: GraphicsAPI, custom_shaders: bool) !FrameState {
                // Uniform buffer contains exactly 1 uniform struct. The
                // uniform data will be undefined so this must be set before
                // a frame is drawn.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Create GPU buffers for our cells.
                //
                // We start them off with a size of 1, which will of course be
                // too small, but they will be resized as needed. This is a bit
                // wasteful but since it's a one-time thing it's not really a
                // huge concern.
                var cells = try CellTextBuffer.init(api.fgBufferOptions(), 1);
                errdefer cells.deinit();
                var cells_bg = try CellBgBuffer.init(api.bgBufferOptions(), 1);
                errdefer cells_bg.deinit();

                // Create a GPU buffer for our background image info.
                var bg_image_buffer = try BgImageBuffer.init(
                    api.bgImageBufferOptions(),
                    1,
                );
                errdefer bg_image_buffer.deinit();

                // Initialize our textures for our font atlas.
                //
                // As with the buffers above, we start these off as small
                // as possible since they'll inevitably be resized anyway.
                const grayscale = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .grayscale,
                });
                errdefer grayscale.deinit();
                const color = try api.initAtlasTexture(&.{
                    .data = undefined,
                    .size = 1,
                    .format = .bgra,
                });
                errdefer color.deinit();

                var custom_shader_state =
                    if (custom_shaders)
                        try CustomShaderState.init(api)
                    else
                        null;
                errdefer if (custom_shader_state) |*state| state.deinit();

                // Initialize the target. Just as with the other resources,
                // start it off as small as we can since it'll be resized.
                const target = try api.initTarget(1, 1);

                return .{
                    .uniforms = uniforms,
                    .cells = cells,
                    .cells_bg = cells_bg,
                    .bg_image_buffer = bg_image_buffer,
                    .grayscale = grayscale,
                    .color = color,
                    .target = target,
                    .custom_shader_state = custom_shader_state,
                };
            }

            pub fn deinit(self: *FrameState) void {
                self.target.deinit();
                self.uniforms.deinit();
                self.cells.deinit();
                self.cells_bg.deinit();
                self.grayscale.deinit();
                self.color.deinit();
                self.bg_image_buffer.deinit();
                if (self.custom_shader_state) |*state| state.deinit();
            }

            fn accumulateDamage(self: *FrameState, damage: Damage) void {
                self.target.pending_damage = self.target.pending_damage.merged(damage);
            }

            fn syncCells(self: *FrameState, contents: *const cellpkg.Contents) !void {
                const upload = contents.uploadSince(self.cells_revision) orelse return;
                try self.cells_bg.syncRange(
                    contents.bg_cells[upload.bg.start..upload.bg.end],
                    upload.bg.start,
                    contents.bg_cells.len,
                );
                try self.cells.syncFromArrayLists(
                    contents.fg_rows,
                    upload.fg.start,
                    upload.fg.end,
                    upload.fg_offset,
                    upload.fg_count,
                );
                self.fg_count = upload.fg_count;
                self.cells_revision = contents.revision;
            }

            pub fn resize(
                self: *FrameState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                self.cells_revision = 0;
                if (self.custom_shader_state) |*state| {
                    try state.resize(api, width, height);
                }
                const target = try api.initTarget(width, height);
                self.target.deinit();
                self.target = target;
            }
        };

        /// State relevant to our custom shaders if we have any.
        const CustomShaderState = struct {
            /// When we have a custom shader state, we maintain a front
            /// and back texture which we use as a swap chain to render
            /// between when multiple custom shaders are defined.
            front_texture: Texture,
            back_texture: Texture,

            /// Shadertoy uses a sampler for accessing the various channel
            /// textures. In Metal, we need to explicitly create these since
            /// the glslang-to-msl compiler doesn't do it for us (as we
            /// normally would in hand-written MSL). To keep it clean and
            /// consistent, we just force all rendering APIs to provide an
            /// explicit sampler.
            ///
            /// Samplers are immutable and describe sampling properties so
            /// we can share the sampler across front/back textures (although
            /// we only need it for the source texture at a time, we don't
            /// need to "swap" it).
            sampler: Sampler,

            uniforms: UniformBuffer,

            const UniformBuffer = Buffer(shadertoy.Uniforms);

            /// Swap the front and back textures.
            pub fn swap(self: *CustomShaderState) void {
                std.mem.swap(Texture, &self.front_texture, &self.back_texture);
            }

            pub fn init(api: GraphicsAPI) !CustomShaderState {
                // Create a GPU buffer to hold our uniforms.
                var uniforms = try UniformBuffer.init(api.uniformBufferOptions(), 1);
                errdefer uniforms.deinit();

                // Initialize the front and back textures at 1x1 px, this
                // is slightly wasteful but it's only done once so whatever.
                const front_texture = try Texture.init(
                    api.textureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.textureOptions(),
                    1,
                    1,
                    null,
                );
                errdefer back_texture.deinit();

                const sampler = try Sampler.init(api.samplerOptions());
                errdefer sampler.deinit();

                return .{
                    .front_texture = front_texture,
                    .back_texture = back_texture,
                    .sampler = sampler,
                    .uniforms = uniforms,
                };
            }

            pub fn deinit(self: *CustomShaderState) void {
                self.front_texture.deinit();
                self.back_texture.deinit();
                self.sampler.deinit();
                self.uniforms.deinit();
            }

            pub fn resize(
                self: *CustomShaderState,
                api: GraphicsAPI,
                width: usize,
                height: usize,
            ) !void {
                const front_texture = try Texture.init(
                    api.textureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer front_texture.deinit();
                const back_texture = try Texture.init(
                    api.textureOptions(),
                    @intCast(width),
                    @intCast(height),
                    null,
                );
                errdefer back_texture.deinit();

                self.front_texture.deinit();
                self.back_texture.deinit();

                self.front_texture = front_texture;
                self.back_texture = back_texture;
            }
        };

        /// The configuration for this renderer that is derived from the main
        /// configuration. This must be exported so that we don't need to
        /// pass around Config pointers which makes memory management a pain.
        pub const DerivedConfig = struct {
            arena: ArenaAllocator,

            font_thicken: bool,
            font_thicken_strength: u8,
            font_features: std.ArrayList([:0]const u8),
            font_styles: font.CodepointResolver.StyleStatus,
            font_shaping_break: configpkg.FontShapingBreak,
            cursor_color: ?configpkg.Config.TerminalColor,
            cursor_opacity: f64,
            cursor_text: ?configpkg.Config.TerminalColor,
            background: terminal.color.RGB,
            background_opacity: f64,
            background_opacity_cells: bool,
            foreground: terminal.color.RGB,
            selection_background: ?configpkg.Config.TerminalColor,
            selection_foreground: ?configpkg.Config.TerminalColor,
            search_background: configpkg.Config.TerminalColor,
            search_foreground: configpkg.Config.TerminalColor,
            search_selected_background: configpkg.Config.TerminalColor,
            search_selected_foreground: configpkg.Config.TerminalColor,
            bold_color: ?terminal.Style.BoldColor,
            faint_opacity: u8,
            min_contrast: f32,
            padding_color: configpkg.WindowPaddingColor,
            custom_shaders: configpkg.RepeatablePath,
            bg_image: ?configpkg.Path,
            bg_image_opacity: f32,
            bg_image_position: configpkg.BackgroundImagePosition,
            bg_image_fit: configpkg.BackgroundImageFit,
            bg_image_repeat: bool,
            links: link.Set,
            vsync: bool,
            colorspace: configpkg.Config.WindowColorspace,
            blending: configpkg.Config.AlphaBlending,
            background_blur: configpkg.Config.BackgroundBlur,
            scroll_to_bottom_on_output: bool,
            custom_shader_animation: configpkg.CustomShaderAnimation,

            pub fn init(
                alloc_gpa: Allocator,
                config: *const configpkg.Config,
            ) !DerivedConfig {
                var arena = ArenaAllocator.init(alloc_gpa);
                errdefer arena.deinit();
                const alloc = arena.allocator();

                // Copy our shaders
                const custom_shaders = try config.@"custom-shader".clone(alloc);

                // Copy our background image
                const bg_image =
                    if (config.@"background-image") |bg|
                        try bg.clone(alloc)
                    else
                        null;

                // Copy our font features
                const font_features = try config.@"font-feature".clone(alloc);

                // Get our font styles
                var font_styles = font.CodepointResolver.StyleStatus.initFill(true);
                font_styles.set(.bold, config.@"font-style-bold" != .false);
                font_styles.set(.italic, config.@"font-style-italic" != .false);
                font_styles.set(.bold_italic, config.@"font-style-bold-italic" != .false);

                // Our link configs
                const links = try link.Set.fromConfig(
                    alloc,
                    config.link.links.items,
                );

                return .{
                    .background_opacity = @max(0, @min(1, config.@"background-opacity")),
                    .background_opacity_cells = config.@"background-opacity-cells",
                    .font_thicken = config.@"font-thicken",
                    .font_thicken_strength = config.@"font-thicken-strength",
                    .font_features = font_features.list,
                    .font_styles = font_styles,
                    .font_shaping_break = config.@"font-shaping-break",

                    .cursor_color = config.@"cursor-color",
                    .cursor_text = config.@"cursor-text",
                    .cursor_opacity = @max(0, @min(1, config.@"cursor-opacity")),

                    .background = config.background.toTerminalRGB(),
                    .foreground = config.foreground.toTerminalRGB(),
                    .bold_color = if (config.@"bold-color") |b| b.toTerminal() else null,
                    .faint_opacity = @intFromFloat(@ceil(config.@"faint-opacity" * 255)),

                    .min_contrast = @floatCast(config.@"minimum-contrast"),
                    .padding_color = config.@"window-padding-color",

                    .selection_background = config.@"selection-background",
                    .selection_foreground = config.@"selection-foreground",
                    .search_background = config.@"search-background",
                    .search_foreground = config.@"search-foreground",
                    .search_selected_background = config.@"search-selected-background",
                    .search_selected_foreground = config.@"search-selected-foreground",

                    .custom_shaders = custom_shaders,
                    .bg_image = bg_image,
                    .bg_image_opacity = config.@"background-image-opacity",
                    .bg_image_position = config.@"background-image-position",
                    .bg_image_fit = config.@"background-image-fit",
                    .bg_image_repeat = config.@"background-image-repeat",
                    .links = links,
                    .vsync = config.@"window-vsync",
                    .colorspace = config.@"window-colorspace",
                    .blending = config.@"alpha-blending",
                    .background_blur = config.@"background-blur",
                    .scroll_to_bottom_on_output = config.@"scroll-to-bottom".output,
                    .custom_shader_animation = config.@"custom-shader-animation",
                    .arena = arena,
                };
            }

            pub fn deinit(self: *DerivedConfig) void {
                const alloc = self.arena.allocator();
                self.links.deinit(alloc);
                self.arena.deinit();
            }
        };

        pub fn init(alloc: Allocator, options: renderer.Options) !Self {
            // Initialize our graphics API wrapper, this will prepare the
            // surface provided by the apprt and set up any API- and surface-
            // specific GPU resources.
            var api = try GraphicsAPI.init(
                alloc,
                options.device,
                options,
            );
            errdefer api.deinit();

            const has_custom_shaders = options.config.custom_shaders.value.items.len > 0;

            // Create the font shaper.
            var font_shaper = try font.Shaper.init(alloc, .{
                .features = options.config.font_features.items,
            });
            errdefer font_shaper.deinit();

            // Initialize all the data that requires a critical font section.
            const font_critical: struct {
                metrics: font.Metrics,
            } = font_critical: {
                const grid: *font.SharedGrid = options.font_grid;
                grid.lock.lockSharedUncancelable(global.io());
                defer grid.lock.unlockShared(global.io());
                break :font_critical .{
                    .metrics = grid.metrics,
                };
            };

            var result: Self = .{
                .alloc = alloc,
                .config = options.config,
                .surface_mailbox = options.surface_mailbox,
                .grid_metrics = font_critical.metrics,
                .size = options.size,
                .focused = true,
                .visible = true,
                .scrollbar = .zero,
                .last_bottom_node = null,
                .last_bottom_y = 0,
                .search_matches = null,
                .search_selected_match = null,
                .search_matches_dirty = false,

                // Render state
                .cells = .{},
                .uniforms = .{
                    .projection_matrix = undefined,
                    .cell_size = undefined,
                    .grid_size = undefined,
                    .grid_padding = undefined,
                    .screen_size = undefined,
                    .padding_extend = .{},
                    .min_contrast = options.config.min_contrast,
                    .cursor_pos = .{ std.math.maxInt(u16), std.math.maxInt(u16) },
                    .cursor_color = undefined,
                    .bg_color = .{
                        options.config.background.r,
                        options.config.background.g,
                        options.config.background.b,
                        // Note that if we're on macOS with glass effects
                        // we'll disable background opacity but we handle
                        // that in updateFrame.
                        @intFromFloat(@round(options.config.background_opacity * 255.0)),
                    },
                    .bools = .{
                        .cursor_wide = false,
                        .use_display_p3 = options.config.colorspace == .@"display-p3",
                        .use_linear_blending = options.config.blending.isLinear(),
                        .use_linear_correction = options.config.blending == .@"linear-corrected",
                    },
                },
                .custom_shader_uniforms = .{
                    .resolution = .{ 0, 0, 1 },
                    .time = 0,
                    .time_delta = 0,
                    .frame_rate = 60, // not currently updated
                    .frame = 0,
                    .channel_time = @splat(@splat(0)), // not currently updated
                    .channel_resolution = @splat(@splat(0)),
                    .mouse = @splat(0), // not currently updated
                    .date = @splat(0), // not currently updated
                    .sample_rate = 0, // N/A, we don't have any audio
                    .current_cursor = @splat(0),
                    .previous_cursor = @splat(0),
                    .current_cursor_color = @splat(0),
                    .previous_cursor_color = @splat(0),
                    .current_cursor_style = 0,
                    .previous_cursor_style = 0,
                    .cursor_visible = 0,
                    .cursor_change_time = 0,
                    .time_focus = 0,
                    .focus = 1, // assume focused initially
                    .palette = @splat(@splat(0)),
                    .background_color = @splat(0),
                    .foreground_color = @splat(0),
                    .cursor_color = @splat(0),
                    .cursor_text = @splat(0),
                    .selection_background_color = @splat(0),
                    .selection_foreground_color = @splat(0),
                },
                .bg_image_buffer = undefined,

                // Fonts
                .font_grid = options.font_grid,
                .font_shaper = font_shaper,
                .font_shaper_cache = font.ShaperCache.init(),

                // Graphics API stuff
                .api = api,
                .swap_chain = null,
                .has_custom_shaders = has_custom_shaders,
                .reinitialize_shaders = true,
                // Shaders are initialized lazily on the render thread.
                .shaders = .uninit,
            };

            // Ensure our undefined values above are correctly initialized.
            result.updateFontGridUniforms();
            result.updateScreenSizeUniforms();
            result.updateBgImageBuffer();
            try result.prepBackgroundImage();

            return result;
        }

        pub fn deinit(self: *Self) void {
            // This only deinitializes and frees CPU-side state
            // and does not free GPU resources like the swap chain and
            // shaders. Those are freed with `releaseGpuResources`.

            if (self.overlay) |*overlay| overlay.deinit(self.alloc);
            self.preedit_text.deinit(self.alloc);
            self.links.deinit(self.alloc);
            self.link_cache.deinit(self.alloc);
            self.terminal_state.deinit(self.alloc);
            if (self.search_selected_match) |*m| m.arena.deinit();
            if (self.search_matches) |*m| m.arena.deinit();

            self.latest_frame.deinit(global.io());

            // Stop and release the display link. Surfaces are destroyed
            // on the main thread, where `close` stops the link before
            // returning. After this the display link callback is never
            // invoked again, so `renderer.Thread` can free the `draw_now`
            // handle the callback points at.
            if (DisplayLink != void) {
                if (self.display_link) |display_link| {
                    display_link.close();
                    self.display_link = null;
                }
            }

            self.cells.deinit(self.alloc);

            self.font_shaper.deinit();
            self.font_shaper_cache.deinit(self.alloc);

            self.config.deinit();
            self.api.deinit();

            self.* = undefined;
        }

        fn initShaders(self: *Self) !void {
            var arena = ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const arena_alloc = arena.allocator();

            // Load our custom shaders
            const custom_shaders: []const [:0]const u8 = shadertoy.loadFromFiles(
                arena_alloc,
                self.config.custom_shaders,
                GraphicsAPI.custom_shader_target,
            ) catch |err| err: {
                log.warn("error loading custom shaders err={}", .{err});
                break :err &.{};
            };

            const has_custom_shaders = custom_shaders.len > 0;

            var shaders = try self.api.initShaders(
                self.alloc,
                custom_shaders,
            );
            errdefer shaders.deinit(self.alloc);

            self.shaders = shaders;
            self.has_custom_shaders = has_custom_shaders;
        }

        /// Callback called by renderer.Thread when it begins.
        pub fn threadEnter(self: *Self, surface: *apprt.Surface) !void {
            // If our API has to do things on thread enter, let it.
            if (@hasDecl(GraphicsAPI, "threadEnter")) {
                try self.api.threadEnter(surface);
            }
        }

        /// Callback called by renderer.Thread when it exits. Called on the
        /// render thread. Releases all GPU resources before the API tears down
        /// its context, since after this the GL context will be gone.
        pub fn threadExit(self: *Self) void {
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // Release swap chain and shaders. Shaders are only freed
                // while unrealized and not every apprt unrealizes before
                // destroying a surface (macOS never does), so mark it
                // unrealized. This also stops any later draw.
                self.display_realized.store(false, .monotonic);
                self.releaseGpuResources();

                // We don't release images in `releaseGpuResources`
                // since it can be called whenever the terminal is
                // occluded or unrealized, and we don't want to
                // reupload images every time that happens.
                self.images.deinit(self.alloc);
                self.images = .empty;

                if (self.bg_image) |img| {
                    img.deinit(self.alloc);
                    self.bg_image = null;
                }
            }

            // If our API has to do things on thread exit, let it.
            if (@hasDecl(GraphicsAPI, "threadExit")) {
                self.api.threadExit();
            }
        }

        /// Called by renderer.Thread when it starts the main loop.
        pub fn loopEnter(self: *Self, thr: *renderer.Thread) !void {
            // If our API has to do things on loop enter, let it.
            if (@hasDecl(GraphicsAPI, "loopEnter")) {
                self.api.loopEnter();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            self.syncDisplayLink(null, &thr.draw_now);
        }

        /// Called by renderer.Thread when it exits the main loop.
        pub fn loopExit(self: *Self) void {
            // If our API has to do things on loop exit, let it.
            if (@hasDecl(GraphicsAPI, "loopExit")) {
                self.api.loopExit();
            }

            // If we don't support a display link we have no work to do.
            if (comptime DisplayLink == void) return;

            // Ask the display link to stop. The stop itself happens on
            // the main thread shortly after. `deinit` later stops the
            // link for certain before anything the display link callback
            // references is freed.
            const display_link = self.display_link orelse return;
            display_link.setRunning(false);
        }

        /// This is called by the GTK apprt after the surface is
        /// reinitialized (e.g. after the widget is re-realized following
        /// a display change or reparenting).
        pub fn displayRealized(self: *Self) !void {
            // If our API has to do things on realize, let it.
            if (@hasDecl(GraphicsAPI, "displayRealized")) {
                self.api.displayRealized();
            }

            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Mark the display as realized. The render thread will lazily
            // rebuild the swap chain and shaders on the next `drawFrame`,
            // which is the right place for GL resource creation (it
            // guarantees a current context on the render thread).
            self.display_realized.store(true, .monotonic);
            self.reinitialize_shaders = true;
            self.target_config_modified = 1;
        }

        /// This is called when the surface is being unrealized.
        /// This can happen because the surface is being closed but
        /// also when moving the window between displays or splitting.
        ///
        /// This runs on the main thread and only updates CPU-side state
        /// here; resource cleanup happens on the render thread via
        /// `releaseGpuResources`.
        pub fn displayUnrealized(self: *Self) void {
            // Lock the draw mutex so that we can safely update state.
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Clearing `display_realized` ensures drawFrame doesn't attempt
            // to rebuild the swap chain or make any graphics API calls.
            // The actual GPU resource release is done by the render thread.
            self.display_realized.store(false, .monotonic);
        }

        /// A thread-safe, single-slot "latest wins" queue. The render thread
        /// calls `push` with the latest frame; the apprt calls `take` in its
        /// snapshot handler to grab the most recent frame. Old frames are
        /// dropped and released. For a terminal this is correct — we never
        /// want to queue up frames behind a slow compositor.
        const LatestFrame = struct {
            const Self = @This();
            mutex: std.Io.Mutex = .init,
            latest: ?ExportedFrame = null,

            pub fn push(self: *LatestFrame, io: std.Io, value: ExportedFrame) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                var next = value;
                if (self.latest) |*old| {
                    if (comptime row_damage_enabled) {
                        if (next == .dmabuf) switch (old.*) {
                            .dmabuf => |*previous| next.dmabuf.update.foldDropped(previous.update),
                            .memory => next.dmabuf.update.damage = .full,
                        };
                    }
                    old.deinit();
                }
                self.latest = next;
            }

            pub fn take(self: *LatestFrame, io: std.Io) ?ExportedFrame {
                if (comptime ExportedFrame == void) return null;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                const result = self.latest orelse return null;
                self.latest = null;
                return result;
            }

            pub fn deinit(self: *LatestFrame, io: std.Io) void {
                if (comptime ExportedFrame == void) return;

                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.latest) |*v| v.deinit();
                self.latest = null;
            }
        };

        /// Push the latest completed frame, replacing if one previously
        /// existed. Called on the render thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn pushFrame(self: *Self, frame: ExportedFrame) void {
            const now = monotonicNow();
            self.pacer.end(now);
            if (comptime supports_idle_release) self.gpu_idle = .{ .release = now };
            return self.latest_frame.push(global.io(), frame);
        }

        /// Take the latest completed frame for the apprt to composite.
        /// Returns null if no frame is available. The caller takes
        /// ownership of the returned frame. Called on the main thread.
        ///
        /// Has no effect for renderers that do not export frames
        /// (i.e. `ExportedFrame == void`).
        pub fn takeFrame(self: *Self) ?ExportedFrame {
            return self.latest_frame.take(global.io());
        }

        /// The apprt commits its latest frame to a display with the given
        /// refresh interval. Called on the main thread.
        pub fn frameCommitted(self: *Self, interval_ns: u64) void {
            self.pacer.tick(monotonicNow(), interval_ns);
        }

        /// The clock for `pacer`.
        pub fn monotonicNow() u64 {
            return @intCast(std.Io.Timestamp.now(global.io(), .awake).nanoseconds);
        }

        /// The display link output callback. CoreVideo invokes this on
        /// its own thread once per display refresh while the link is
        /// running. All it does is wake the render thread, which then
        /// draws a frame.
        fn displayLinkCallback(
            _: *macos.video.DisplayLink,
            ud: ?*xev.Async,
        ) void {
            const draw_now = ud orelse return;
            draw_now.notify() catch |err| {
                log.err("error notifying draw_now err={}", .{err});
            };
        }

        /// Mark the full screen as dirty so that we redraw everything.
        pub inline fn markDirty(self: *Self) void {
            self.terminal_state.dirty = .full;
            self.link_cache.invalidate();
        }

        /// Called when the window moves to a different display, with
        /// the CGDirectDisplayID of the new one. The display link is
        /// bound to that display so that it follows its refresh rate.
        ///
        /// Must be called on the render thread.
        pub fn setMacOSDisplayID(
            self: *Self,
            id: u32,
            draw_now: *xev.Async,
        ) !void {
            if (comptime DisplayLink == void) return;
            self.syncDisplayLink(id, draw_now);
        }

        /// The cadence of continuous (draw-only) animation wakes,
        /// i.e. 120fps, and the floor for any animation wake delay.
        pub const draw_interval_ms: u64 = 8;

        /// A point in the future when the renderer needs to be driven
        /// again to keep animating, and what kind of drive it needs.
        pub const AnimationWake = struct {
            /// Delay in milliseconds until the wake is due.
            delay_ms: u64,
            kind: Kind,

            pub const Kind = enum {
                /// A redraw alone suffices, no updateFrame. Much cheaper
                /// than `update`.
                draw,

                /// Frame data must be updated first: updateFrame, then draw.
                update,
            };
        };

        /// The soonest animation wake this renderer needs, if any:
        /// custom shader animation wants continuous draw-only wakes
        /// at draw_interval_ms while active, and a running Kitty
        /// graphics animation wants an update wake when its next
        /// frame is due. The renderer thread drives its animation
        /// timer off this, re-querying after every wake.
        ///
        /// Must be called on the render thread.
        pub fn animationWake(self: *const Self) ?AnimationWake {
            const draw_delay: ?u64 = if (self.customShaderAnimating() or self.accessibility_dirty or
                self.scrollbar_dirty.load(.monotonic)) draw_interval_ms else null;

            // Kitty animations tick during updateFrame; between
            // updates the deadline is absolute on the animation
            // clock, so a stream of draw wakes recomputing this
            // cannot starve it into the future.
            const kitty_delay: ?u64 = kitty: {
                if (self.synchronized_output) break :kitty null;
                const next = self.kitty_animation_next_ms orelse break :kitty null;
                const base = self.kitty_animation_clock orelse break :kitty null;
                const now: std.Io.Timestamp = .now(global.io(), .awake);
                const now_ms: u64 = @intCast(@divTrunc(
                    base.durationTo(now).nanoseconds,
                    std.time.ns_per_ms,
                ));
                // Never wake faster than the draw interval; an
                // overdue frame is picked up on the next wake.
                break :kitty @max(next -| now_ms, draw_interval_ms);
            };

            // An update wake includes a draw, so it wins ties.
            if (kitty_delay) |k| {
                if (draw_delay == null or k <= draw_delay.?) {
                    return .{ .delay_ms = k, .kind = .update };
                }
            }

            if (draw_delay) |delay| return .{ .delay_ms = delay, .kind = .draw };

            return null;
        }

        fn customShaderAnimating(self: *const Self) bool {
            return self.has_custom_shaders and switch (self.config.custom_shader_animation) {
                .false => false,
                .always => true,
                .true => self.focused,
            };
        }

        /// Returns true if the display link is running, meaning frames
        /// are paced by display refresh. In that case the render thread
        /// must only draw when the display link wakes it through
        /// `draw_now`, and not on its own.
        ///
        /// This reflects the link's actual state. Right after
        /// `syncDisplayLink` asks the link to start, this is still false
        /// until the main thread starts it, and the render thread draws
        /// immediately in the meantime.
        pub fn hasVsync(self: *const Self) bool {
            if (comptime DisplayLink == void) return false;
            const display_link = self.display_link orelse return false;
            return display_link.isRunning();
        }

        /// Callback when the focus changes for the terminal this is rendering.
        ///
        /// Must be called on the render thread.
        pub fn setFocus(self: *Self, focus: bool) !void {
            assert(self.focused != focus);

            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                self.focused = focus;
                self.custom_shader_focused_changed = true;
                if (self.has_custom_shaders) self.frame_dirty = true;
            }
            self.syncDisplayLink(null, null);
        }

        /// Called by the apprt or by the active frame on export fallback.
        pub fn setPresentationHealth(self: *Self, health: Health) void {
            self.presentation_health.store(health, .seq_cst);
        }

        /// Returns how well frames can be presented.
        pub fn presentationHealth(self: *Self) Health {
            return self.presentation_health.load(.seq_cst);
        }

        /// Callback when the window is visible or occluded.
        ///
        /// Must be called on the render thread.
        pub fn setVisible(self: *Self, visible: bool) void {
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                self.visible = visible;
                if (visible) {
                    // The presenter may have dropped its frame while hidden.
                    // Present our retained cells even if none have changed.
                    self.frame_dirty = true;
                    if (comptime supports_context_release) {
                        if (self.gpu_idle == .context) self.gpu_idle = .none;
                    }
                } else {
                    // Drop only an unconsumed export. The presenter owns any
                    // frame it has already taken.
                    self.latest_frame.deinit(global.io());
                    self.releaseGpuResources();
                    if (comptime supports_context_release) {
                        if (!self.context_released and self.canReleaseContext()) {
                            self.gpu_idle = .{ .context = monotonicNow() };
                        }
                    }
                }
            }

            self.syncDisplayLink(null, null);
        }

        /// True if dropping the context would not throw away GPU-only state
        /// that has no CPU copy to rebuild from.
        fn canReleaseContext(self: *const Self) bool {
            if (self.has_custom_shaders) return false;
            if (self.bg_image) |img| {
                if (img.hasTexture()) return false;
            }
            var it = self.images.images.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.image.hasTexture()) return false;
            }
            return true;
        }

        /// Recreate the graphics context if it was released while hidden. The
        /// next draw rebuilds everything else through the same paths that
        /// follow a hide or an unrealize.
        ///
        /// Caller holds draw_mutex on the render thread.
        fn ensureContext(self: *Self) !void {
            if (comptime !supports_context_release) return;
            if (!self.context_released) return;
            try self.api.recreateContext();
            self.context_released = false;
            self.reinitialize_shaders = true;
            self.frame_dirty = true;
            if (@hasDecl(GraphicsAPI, "setViewport")) {
                self.api.setViewport(self.size.screen.width, self.size.screen.height);
            }
        }

        /// Release the graphics context after the surface has been hidden
        /// long enough. The driver keeps megabytes of memory and several
        /// threads for every context.
        ///
        /// Caller holds draw_mutex on the render thread.
        pub fn releaseHiddenContext(self: *Self) void {
            comptime assert(supports_context_release);
            assert(!self.context_released);
            defer self.gpu_idle = .none;
            if (self.visible or !self.canReleaseContext()) return;

            self.releaseGpuResources();
            if (!self.shaders.defunct) self.shaders.deinit(self.alloc);
            self.api.releaseContext();
            self.context_released = true;

            // The next update captures the terminal again. Keep the cells,
            // because they are what we draw if synchronized output holds
            // back that update.
            self.resetTerminalState();

            // glibc keeps what the driver just freed, so return it now.
            if (comptime builtin.target.isGnuLibC()) _ = malloc_trim(0);
        }

        /// Release the render targets, atlas copies, and per-frame buffers.
        /// Keep image textures to avoid reuploading them on the next draw.
        ///
        /// Caller holds draw_mutex on the render thread with a current
        /// graphics context, including when the display is unrealized.
        pub fn releaseGpuResources(self: *Self) void {
            // Without a context there is nothing left to release.
            if (comptime supports_context_release) {
                if (self.context_released) return;
            }

            const had_swap_chain = self.swap_chain != null;
            if (self.swap_chain) |*sc| {
                // Wait for all in-flight frames before freeing their buffers.
                sc.deinit();
                self.swap_chain = null;
            }
            // The private draw target and Kitty placement buffers can only
            // have been allocated while a swap chain exists.
            if (@hasDecl(GraphicsAPI, "releaseDrawTarget")) self.api.releaseDrawTarget();
            self.images.releaseKittyBuffers();

            const realized = self.display_realized.load(.monotonic);
            const release_shaders = !realized and !self.shaders.defunct;
            if (release_shaders) self.shaders.deinit(self.alloc);

            if (comptime @hasDecl(GraphicsAPI, "resourcesReleased")) {
                if (had_swap_chain or release_shaders) self.api.resourcesReleased();
            }

            if (comptime supports_idle_release) {
                if (!realized) {
                    // A hidden surface still has its context to release.
                    if (self.gpu_idle != .context) self.gpu_idle = .none;
                } else if (had_swap_chain) {
                    self.gpu_idle = .{ .cleanup = monotonicNow() };
                }
            }
        }

        /// Let the driver reclaim expired buffer cache entries once.
        /// Caller holds draw_mutex on the render thread.
        pub fn cleanupIdleGpuResources(self: *Self) void {
            assert(self.gpu_idle == .cleanup);
            self.gpu_idle = .none;
            self.api.resourcesReleased();
        }

        /// Create the display link if needed, then ask it to match the
        /// current surface state: bound to `display_id` if one is given,
        /// and running only while the surface is visible and has
        /// something to draw (rebuilt cells or a running animation).
        ///
        /// `draw_now` is required the first time this is called, since
        /// creating the link needs the handle its callback will notify.
        /// Later calls can pass null.
        ///
        /// Must be called on the render thread. This never blocks. The
        /// display link applies the requested state on the main thread
        /// shortly after, because starting and stopping a CVDisplayLink
        /// anywhere else can deadlock against CoreVideo's own display
        /// reconfiguration handling. See `renderer/DisplayLink.zig`
        /// for the full explanation.
        fn syncDisplayLink(
            self: *Self,
            display_id: ?u32,
            draw_now: ?*xev.Async,
        ) void {
            if (comptime DisplayLink == void) return;

            const display_link = self.display_link orelse display_link: {
                if (!self.config.vsync) return;
                const callback = draw_now orelse return;
                const result = DisplayLink.create(
                    self.alloc,
                    xev.Async,
                    &displayLinkCallback,
                    callback,
                ) catch |err| {
                    // A locked macOS session can temporarily have no active
                    // displays. Rendering continues without vsync and the
                    // next call to this function tries again.
                    log.warn("error creating display link; using fallback rendering err={}", .{err});
                    return;
                };

                self.display_link = result;
                log.info("created display link", .{});
                break :display_link result;
            };

            if (display_id) |id| display_link.setDisplay(id);

            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());
            display_link.setRunning(self.visible and
                (self.frame_dirty or self.customShaderAnimating() or
                    self.scrollbar_dirty.load(.monotonic)));
        }

        /// Set the new font grid.
        ///
        /// Must be called on the render thread.
        pub fn setFontGrid(self: *Self, grid: *font.SharedGrid) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // Update our grid
            self.font_grid = grid;
            self.font_lookup_cache.clear();

            // Update all our textures so that they sync on the next frame.
            // We can modify this without a lock because the GPU does not
            // touch this data. A released swap chain is rebuilt with
            // fresh frames that sync all textures on first use.
            if (self.swap_chain) |*sc| for (&sc.frames) |*frame| {
                frame.grayscale_modified = null;
                frame.color_modified = null;
            };

            // Get our metrics from the grid. This doesn't require a lock because
            // the metrics are never recalculated.
            const metrics = grid.metrics;
            self.grid_metrics = metrics;

            // Reset our shaper cache. If our font changed (not just the size) then
            // the data in the shaper cache may be invalid and cannot be used, so we
            // always clear the cache just in case.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            // Update cell size.
            self.overlay_dirty = true;
            self.size.cell = .{
                .width = metrics.cell_width,
                .height = metrics.cell_height,
            };

            // Update relevant uniforms
            self.updateFontGridUniforms();

            // Force a full rebuild, because cached rows may still reference
            // an outdated atlas from the old grid and this can cause garbage
            // to be rendered.
            self.markDirty();
        }

        /// Update uniforms that are based on the font grid.
        ///
        /// Caller must hold the draw mutex.
        fn updateFontGridUniforms(self: *Self) void {
            self.uniforms.cell_size = .{
                @floatFromInt(self.grid_metrics.cell_width),
                @floatFromInt(self.grid_metrics.cell_height),
            };
        }

        fn resetTerminalState(self: *Self) void {
            self.terminal_state.deinit(self.alloc);
            self.terminal_state = .empty;
            self.link_cache.invalidate();
        }

        /// Update the frame data.
        pub fn updateFrame(
            self: *Self,
            state: *renderer.State,
            cursor_blink_visible: bool,
        ) Allocator.Error!void {
            // CoreText shaping accumulates objects for deferred release over
            // the course of a frame. Always flush those objects, including
            // when rebuilding the frame fails due to memory pressure.
            defer self.font_shaper.endFrame();

            // We fully deinit and reset the terminal state every so often
            // so that a particularly large terminal state doesn't cause
            // the renderer to hold on to retained memory.
            //
            // Frame count is ~12 minutes at 120Hz.
            const max_terminal_state_frame_count = 100_000;
            if (self.terminal_state_frame_count >= max_terminal_state_frame_count) {
                self.resetTerminalState();
                self.terminal_state_frame_count = 0;
            }

            // Data we extract out of the critical area.
            const Critical = struct {
                links: ?terminal.RenderState.CellSet,
                link_lookup_failed: bool,
                mouse: renderer.State.Mouse,
                preedit: ?renderer.State.Preedit,
                preedit_changed: bool,
                scrollbar: terminal.Scrollbar,
                overlay_features: OverlayFeatures,
            };

            // Update all our data as tightly as possible within the mutex.
            var critical: Critical = critical: {
                state.lockDemand(global.io());
                defer state.unlockDemand(global.io());

                self.synchronized_output = state.terminal.modes.get(.synchronized_output);
                if (self.synchronized_output) return;

                const preedit = state.preedit;
                const preedit_changed = try self.cachePreedit(preedit);

                // If scroll-to-bottom on output is enabled, check if the final line
                // changed by comparing the bottom-right pin. If the node pointer or
                // y offset changed, new content was added to the screen.
                // Update this BEFORE we update our render state so we can
                // draw the new scrolled data immediately.
                if (self.config.scroll_to_bottom_on_output) scroll: {
                    const br = state.terminal.screens.active.pages.getBottomRight(.screen) orelse break :scroll;

                    // If the pin hasn't changed, then don't scroll.
                    if (self.last_bottom_node == @intFromPtr(br.node) and
                        self.last_bottom_y == br.y) break :scroll;

                    // Update tracked pin state for next frame
                    self.last_bottom_node = @intFromPtr(br.node);
                    self.last_bottom_y = br.y;

                    // Scroll
                    state.terminal.scrollViewport(.bottom);
                }

                // Advance any running Kitty graphics animations to the
                // frame due now, and remember when the next frame is
                // due (as an absolute deadline, see animationWake) so
                // the renderer thread can schedule a wakeup for it.
                //
                // This runs before the render state update. Advancing
                // a frame gives the image a new generation, so the
                // update then reports placements with the new frame,
                // and the frame is uploaded and drawn right away.
                self.kitty_animation_next_ms = next: {
                    // Likely case: we have no kitty images, so do nothing.
                    const storage = &state.terminal.screens.active.kitty_images;
                    if (storage.images.count() == 0) break :next null;

                    const now: std.Io.Timestamp = .now(global.io(), .awake);
                    const base = self.kitty_animation_clock orelse base: {
                        self.kitty_animation_clock = now;
                        break :base now;
                    };
                    const now_ms: u64 = @intCast(@divTrunc(
                        base.durationTo(now).nanoseconds,
                        std.time.ns_per_ms,
                    ));
                    const delay = storage.animationTick(
                        global.io(),
                        now_ms,
                    ) orelse break :next null;
                    break :next now_ms + delay;
                };

                // Begin the update of our terminal state. Work that
                // doesn't require terminal access (e.g. style
                // denormalization) is deferred to the endUpdate call
                // outside of this critical section, keeping our lock
                // hold time as short as possible.
                // These flags describe the presentation overlays, not copied
                // terminal content. Their old and new footprints are diffed below.
                state.terminal.flags.dirty.preedit = false;
                state.terminal.screens.active.dirty.hyperlink_hover = false;
                self.terminal_state.reuse_rows = true;
                self.terminal_state.beginUpdate(self.alloc, state.terminal) catch |err| {
                    self.resetTerminalState();
                    return err;
                };
                self.link_cache.observe(&self.terminal_state);

                // If our terminal state is dirty at all we need to redo
                // the viewport search.
                if (self.terminal_state.dirty != .false) {
                    state.terminal.flags.search_viewport_dirty = true;
                    self.terminal_state_frame_count += 1;
                }

                // Get our scrollbar out of the terminal. We synchronize
                // the scrollbar read with frame data updates because this
                // naturally limits the number of calls to this method (it
                // can be expensive) and also makes it so we don't need another
                // cross-thread mailbox message within the IO path.
                const scrollbar = state.terminal.screens.active.pages.scrollbar();

                // Rebuild our Kitty image placements when the placements
                // or the images changed. The render state update above
                // has already positioned every placement, so this is
                // cheap. Most frames that only change text skip it.
                if (self.images.kittyRequiresUpdate(
                    state.terminal,
                    &self.terminal_state,
                )) {
                    // We need to grab the draw mutex since this updates
                    // our image state that drawFrame uses.
                    self.draw_mutex.lockUncancelable(global.io());
                    defer self.draw_mutex.unlock(global.io());
                    self.images.kittyUpdate(
                        self.alloc,
                        state.terminal,
                        &self.terminal_state,
                    );
                    self.frame_dirty = true;
                }

                // Get our OSC8 links we're hovering if we have a mouse.
                // This requires terminal state because of URLs.
                var link_lookup_failed = false;
                const links: ?terminal.RenderState.CellSet = osc8: {
                    if (self.terminal_state.dirty == .false) {
                        if (self.link_mouse) |mouse| {
                            if (std.meta.eql(mouse, state.mouse)) break :osc8 null;
                        }
                    }
                    // If our mouse isn't hovering, we have no links.
                    const vp = state.mouse.point orelse break :osc8 .empty;

                    // If the right mods aren't pressed, then we can't match.
                    if (!state.mouse.mods.equal(inputpkg.ctrlOrSuper(.{})))
                        break :osc8 .empty;

                    break :osc8 self.terminal_state.linkCells(
                        self.alloc,
                        vp,
                    ) catch |err| {
                        log.warn("error searching for OSC8 links err={}", .{err});
                        link_lookup_failed = true;
                        break :osc8 .empty;
                    };
                };

                const overlay_features: OverlayFeatures = if (state.inspector) |insp|
                    .init(insp.rendererInfo().features.values())
                else
                    .{};

                break :critical .{
                    .links = links,
                    .link_lookup_failed = link_lookup_failed,
                    .mouse = state.mouse,
                    .preedit = if (preedit != null) .{ .codepoints = self.preedit_text.items } else null,
                    .preedit_changed = preedit_changed,
                    .scrollbar = scrollbar,
                    .overlay_features = overlay_features,
                };
            };

            // Outside the critical area, complete the update we began
            // within it. This must be done before anything reads the
            // render state (e.g. rebuildCells).
            self.terminal_state.endUpdate();

            // Regex matching uses the same viewport and mouse snapshot as OSC 8.
            if (critical.links) |*links| {
                defer links.deinit(self.alloc);
                self.link_mouse = if (critical.link_lookup_failed) null else critical.mouse;
                self.config.links.renderCellMap(
                    self.alloc,
                    &self.link_cache,
                    links,
                    &self.terminal_state,
                    critical.mouse.point,
                    critical.mouse.mods,
                ) catch |err| {
                    self.link_mouse = null;
                    log.warn("error searching for regex links err={}", .{err});
                };

                const snapshot = &self.terminal_state;
                const dirty = snapshot.row_data.items(.dirty)[snapshot.viewportStart()..][0..snapshot.rows];
                invalidateLinks(dirty, &self.links, links, snapshot.row_shift);
                std.mem.swap(terminal.RenderState.CellSet, &self.links, links);
            }

            // Clear our highlight state and update.
            if (self.search_matches_dirty or self.terminal_state.dirty != .false) {
                const only_dirty = !self.search_matches_dirty and self.terminal_state.dirty == .partial;
                self.search_matches_dirty = false;

                // Unchanged matches follow retained rows by their page pins.
                const row_data = self.terminal_state.row_data.slice();
                const range = self.terminal_state.rowDataRange();
                var any_dirty: bool = false;
                for (
                    row_data.items(.highlights)[range.start..range.end],
                    row_data.items(.dirty)[range.start..range.end],
                ) |*highlights, *dirty| {
                    if (only_dirty and !dirty.*) continue;
                    if (highlights.items.len > 0) {
                        highlights.clearRetainingCapacity();
                        dirty.* = true;
                        any_dirty = true;
                    }
                }
                if (any_dirty and self.terminal_state.dirty == .false) {
                    self.terminal_state.dirty = .partial;
                }

                // Highlights added earlier take priority.
                const appendHighlights: *const @TypeOf(terminal.RenderState.updateHighlightsFlattened) =
                    if (only_dirty)
                        &terminal.RenderState.updateDirtyHighlightsFlattened
                    else
                        &terminal.RenderState.updateHighlightsFlattened;

                if (self.search_selected_match) |m| {
                    appendHighlights(
                        &self.terminal_state,
                        self.alloc,
                        @backingInt(HighlightTag.search_match_selected),
                        &.{m.match},
                    ) catch |err| {
                        self.search_matches_dirty = true;
                        log.warn("error updating search selected highlight err={}", .{err});
                    };
                }

                if (self.search_matches) |m| {
                    appendHighlights(
                        &self.terminal_state,
                        self.alloc,
                        @backingInt(HighlightTag.search_match),
                        m.matches,
                    ) catch |err| {
                        self.search_matches_dirty = true;
                        log.warn("error updating search highlights err={}", .{err});
                    };
                }
            }

            // From this point forward no more errors.
            errdefer comptime unreachable;

            const cursor_position: ?terminal.Coordinate = if (self.terminal_state.cursor.viewport) |vp|
                .{ .x = vp.x, .y = vp.y }
            else
                null;
            const caret_moved = if (comptime @hasDecl(apprt.Surface, "checkAccessibility"))
                !std.meta.eql(cursor_position, self.cursor_position)
            else
                false;

            const overlay_changed = !self.overlay_features.eql(&critical.overlay_features) or
                (critical.overlay_features.len > 0 and
                    (self.overlay_dirty or self.overlay == null or self.terminal_state.dirty != .false));
            // Acquire the draw mutex for all remaining state updates.
            {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());

                // Build our GPU cells
                const rebuilt = self.rebuildCells(
                    critical.preedit,
                    critical.preedit_changed,
                    cursor_position,
                    renderer.cursorStyle(&self.terminal_state, .{
                        .preedit = critical.preedit != null,
                        .focused = self.focused,
                        .blink_visible = cursor_blink_visible,
                    }),
                    &self.links,
                );
                if (rebuilt) |_| {} else |err| {
                    // This means we weren't able to allocate our buffer
                    // to update the cells. In this case, we continue with
                    // our old buffer (frozen contents) and log it.
                    comptime assert(@TypeOf(err) == error{OutOfMemory});
                    log.warn("error rebuilding GPU cells err={}", .{err});
                }

                // The scrollbar is only emitted during draws so we also
                // check the scrollbar cache here and update if needed.
                // This is pretty fast.
                if (!self.scrollbar.eql(critical.scrollbar)) {
                    self.scrollbar = critical.scrollbar;
                    self.scrollbar_dirty.store(true, .monotonic);
                }

                // Update our background color
                const old_bg = self.uniforms.bg_color;
                self.uniforms.bg_color = .{
                    self.terminal_state.colors.background.r,
                    self.terminal_state.colors.background.g,
                    self.terminal_state.colors.background.b,
                    @intFromFloat(@round(self.config.background_opacity * 255.0)),
                };

                // If we're on macOS and have glass styles, we remove
                // the background opacity because the glass effect handles
                // it.
                if (comptime builtin.target.os.tag == .macos) switch (self.config.background_blur) {
                    .@"macos-glass-regular",
                    .@"macos-glass-clear",
                    => self.uniforms.bg_color[3] = 0,

                    else => {},
                };

                if (!std.mem.eql(u8, &old_bg, &self.uniforms.bg_color)) self.frame_dirty = true;

                if (overlay_changed) {
                    self.frame_dirty = true;
                    self.rebuildOverlay(critical.overlay_features.slice()) catch |err| {
                        log.warn("error rebuilding overlay surface err={}", .{err});
                    };
                    if (self.images.overlayUpdate(self.alloc, self.overlay)) |_| {
                        self.overlay_features = critical.overlay_features;
                        self.overlay_dirty = false;
                    } else |err| {
                        self.overlay_dirty = true;
                        log.warn("error updating overlay images err={}", .{err});
                    }
                }

                self.updateCustomShaderUniformsFromState();
                self.terminal_state.dirty = if (rebuilt) |_| .false else |_| .full;

                if (comptime @hasDecl(apprt.Surface, "checkAccessibility")) {
                    if (caret_moved and state.accessibility_wake.load(.monotonic) == .idle and
                        !self.needsDraw())
                    {
                        self.accessibility_dirty = true;
                    }
                }
            }

            // Start the display link now that the rebuilt frame is ready.
            self.syncDisplayLink(null, null);
        }

        /// Retry a nonvisual accessibility check if the app queue was full.
        /// Only the render thread may call this.
        pub fn flushAccessibility(self: *Self, state: *renderer.State) void {
            if (comptime !@hasDecl(apprt.Surface, "checkAccessibility")) return;
            if (!self.accessibility_dirty) return;

            const wake = &state.accessibility_wake;
            if (wake.cmpxchgStrong(.idle, .queued, .monotonic, .monotonic) != null) {
                self.accessibility_dirty = false;
                return;
            }
            if (self.surface_mailbox.push(.{ .accessibility_check = {} }, .instant) > 0) {
                self.accessibility_dirty = false;
            } else {
                _ = wake.cmpxchgStrong(.queued, .idle, .monotonic, .monotonic);
            }
        }

        /// Caller holds draw_mutex.
        fn needsDraw(self: *Self) bool {
            return self.frame_dirty or self.reinitialize_shaders or self.customShaderAnimating() or
                self.health.load(.monotonic) != .healthy or
                self.presentationHealth() != self.drawn_presentation_health;
        }

        /// Draw the frame to the screen.
        ///
        /// If `sync` is true, this will synchronously block until
        /// the frame is finished drawing and has been presented.
        pub fn drawFrame(
            self: *Self,
            sync: bool,
        ) !void {
            // Everything that touches draw state happens under the draw
            // mutex. The display link is synced after the mutex is
            // released. It doesn't need the lock, and this keeps the
            // critical section to just drawing.
            const sync_display_link = locked: {
                self.draw_mutex.lockUncancelable(global.io());
                defer self.draw_mutex.unlock(global.io());
                break :locked try self.drawFrameLocked(sync);
            };

            if (sync_display_link) self.syncDisplayLink(null, null);
        }

        /// The body of `drawFrame`. Must be called with `draw_mutex` held.
        ///
        /// Returns true if the display link should be resynced once the
        /// draw mutex is released. This is only ever true on the no-redraw
        /// path, which a sync draw never takes. Sync draws come from the
        /// main thread, so this keeps `syncDisplayLink` on the render
        /// thread as its contract requires.
        fn drawFrameLocked(
            self: *Self,
            sync: bool,
        ) !bool {
            if (!self.visible or !self.display_realized.load(.monotonic)) return false;

            // A released context must be rebuilt before any GL calls below,
            // including surfaceSize and target creation.
            try self.ensureContext();

            // After the graphics API is complete (so we defer) we want to
            // update our scrollbar state.
            defer if (self.scrollbar_dirty.load(.monotonic)) {
                // A full app mailbox keeps the notification pending for retry.
                if (self.surface_mailbox.push(.{
                    .scrollbar = self.scrollbar,
                }, .instant) > 0) self.scrollbar_dirty.store(false, .monotonic);
            };

            // OpenGL's viewport is changed only by setScreenSize. Metal's
            // surface size may change independently of the renderer mailbox.
            const needs_draw = sync or self.needsDraw();
            if (comptime @hasDecl(GraphicsAPI, "setViewport")) {
                if (!needs_draw) return true;
            }

            // Let our graphics API do any bookkeeping, etc.
            // that it needs to do before / after `drawFrame`.
            self.api.drawFrameStart();
            defer self.api.drawFrameEnd();

            // Retrieve the most up-to-date surface size from the Graphics API
            const surface_size = try self.api.surfaceSize();

            // If either of our surface dimensions is zero
            // then drawing is absurd, so we just return.
            if (surface_size.width == 0 or surface_size.height == 0) return false;

            const size_changed =
                self.size.screen.width != surface_size.width or
                self.size.screen.height != surface_size.height;

            if (!needs_draw and !size_changed) {
                // Ask our caller to resync the display link once the draw
                // mutex is released, because we can probably pause the
                // display link at this point.
                return true;
            }
            self.frame_dirty = false;
            self.drawn_presentation_health = self.presentationHealth();
            errdefer self.frame_dirty = true;

            // A released swap chain can be recreated only with a current
            // graphics context, which is guaranteed here.
            if (self.swap_chain == null) {
                self.swap_chain = try SwapChain.init(self.api, self.has_custom_shaders);
            }
            const swap_chain = &self.swap_chain.?;

            // Successful exports record their time in pushFrame. Record an
            // idle deadline even if the draw couldn't produce an export.
            if (comptime supports_idle_release) self.gpu_idle = .none;
            defer if (comptime supports_idle_release) {
                if (self.gpu_idle == .none) self.gpu_idle = .{ .release = monotonicNow() };
            };

            // Wait for a frame to be available.
            const frame = swap_chain.nextFrame();
            var frame_started = false;
            errdefer {
                frame.cells_revision = 0;
                self.frame_dirty = true;
                if (comptime row_damage_enabled) {
                    self.cells.drawn_revision = 0;
                    swap_chain.damage_uniforms = null;
                }
                if (!frame_started) swap_chain.releaseFrame();
            }
            // log.debug("drawing frame index={}", .{swap_chain.frame_index});

            // If we need to reinitialize our shaders, do so.
            const shaders_changed = self.reinitialize_shaders;
            if (shaders_changed) {
                self.shaders.deinit(self.alloc);
                try self.initShaders();
                self.reinitialize_shaders = false;
            }

            // Our shaders should not be defunct at this point.
            assert(!self.shaders.defunct);

            // If we have custom shaders, make sure we have the
            // custom shader state in our frame state, otherwise
            // if we have a state but don't need it we remove it.
            if (self.has_custom_shaders) {
                if (frame.custom_shader_state == null) {
                    frame.custom_shader_state = try .init(self.api);
                    try frame.custom_shader_state.?.resize(
                        self.api,
                        surface_size.width,
                        surface_size.height,
                    );
                }
            } else if (frame.custom_shader_state) |*state| {
                state.deinit();
                frame.custom_shader_state = null;
            }

            // If our stored size doesn't match the
            // surface size we need to update it.
            if (size_changed) {
                self.size.screen = .{
                    .width = surface_size.width,
                    .height = surface_size.height,
                };
                self.updateScreenSizeUniforms();
            }

            // If this frame's target isn't the correct size, or the target
            // config has changed (such as when the blending mode changes),
            // remove it and replace it with a new one with the right values.
            const target_changed = frame.target.width != self.size.screen.width or
                frame.target.height != self.size.screen.height or
                frame.target_config_modified != self.target_config_modified;
            if (target_changed) {
                try frame.resize(
                    self.api,
                    self.size.screen.width,
                    self.size.screen.height,
                );
                frame.target_config_modified = self.target_config_modified;
            }

            // Upload images to the GPU as necessary.
            _ = self.images.upload(self.alloc, &self.api);

            // Upload the background image to the GPU as necessary.
            try self.uploadBackgroundImage();

            // Update per-frame custom shader uniforms.
            try self.updateCustomShaderUniformsForFrame();

            // Setup our frame data
            try frame.uniforms.sync(&.{self.uniforms});
            try frame.syncCells(&self.cells);

            // If our background image buffer has changed, sync it.
            if (frame.bg_image_buffer_modified != self.bg_image_buffer_modified) {
                try frame.bg_image_buffer.sync(&.{self.bg_image_buffer});

                frame.bg_image_buffer_modified = self.bg_image_buffer_modified;
            }

            const grayscale_replaced = try self.syncAtlasTexture(&self.font_grid.atlas_grayscale, &frame.grayscale, &frame.grayscale_modified);
            const color_replaced = try self.syncAtlasTexture(&self.font_grid.atlas_color, &frame.color, &frame.color_modified);

            // Get a frame context from the graphics API.
            var frame_ctx = try self.api.beginFrame(self, &frame.target);
            frame_started = true;
            defer frame_ctx.complete(sync);
            errdefer if (comptime row_damage_enabled) {
                frame_ctx.failed = true;
            };

            if (comptime row_damage_enabled) {
                const simple = self.drawn_presentation_health == .healthy and
                    !self.has_custom_shaders and self.bg_image == null and
                    self.images.kitty_placements.items.len == 0 and self.overlay == null;
                const force_full = !simple or sync or size_changed or target_changed or shaders_changed or
                    grayscale_replaced or color_replaced or !frame_ctx.draw_target.contents_valid or
                    self.health.load(.monotonic) != .healthy;
                frame_ctx.damage = if (!force_full and swap_chain.damage_uniforms != null)
                    self.rowDamage(swap_chain.damage_uniforms.?)
                else
                    .full;

                self.cells.drawn_revision = if (simple) self.cells.revision else 0;
                swap_chain.damage_uniforms = if (simple) self.uniforms else null;
                for (&swap_chain.frames) |*slot| slot.accumulateDamage(frame_ctx.damage);
            }

            const draw_main_pass = if (comptime row_damage_enabled) frame_ctx.damage != .none else true;
            if (draw_main_pass) {
                var pass = frame_ctx.renderPass(&.{.{
                    .target = if (frame.custom_shader_state) |state|
                        .{ .texture = state.back_texture }
                    else
                        .{ .target = frame.target },
                    .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                }});
                defer pass.complete();

                // First we draw our background image, if we have one.
                // The bg image shader also draws the main bg color.
                //
                // Otherwise, if we don't have a background image, we
                // draw the background color by itself in its own step.
                //
                // NOTE: We don't use the clear_color for this because that
                //       would require us to do color space conversion on the
                //       CPU-side. In the future when we have utilities for
                //       that we should remove this step and use clear_color.

                if (self.bg_image) |img| switch (img) {
                    .ready => |texture| pass.step(.{
                        .pipeline = self.shaders.pipelines.bg_image,
                        .uniforms = frame.uniforms.buffer,
                        .buffers = &.{frame.bg_image_buffer.buffer},
                        .textures = &.{texture},
                        .draw = .{ .type = .triangle, .vertex_count = 3 },
                    }),
                    else => {},
                } else {
                    pass.step(.{
                        .pipeline = self.shaders.pipelines.bg_color,
                        .uniforms = frame.uniforms.buffer,
                        .buffers = &.{ null, frame.cells_bg.buffer },
                        .draw = .{ .type = .triangle, .vertex_count = 3 },
                    });
                }

                // Then we draw any kitty images that need
                // to be behind text AND cell backgrounds.
                self.images.draw(
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_below_bg,
                );

                // Cell backgrounds blend over the base background and images.
                const bg_rows: usize = if (self.cells.bg_cells.len == 0) 0 else self.cells.size.rows;
                pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_bg,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{ null, frame.cells_bg.buffer },
                    .draw = .{
                        .type = .triangle_strip,
                        .vertex_count = if (bg_rows == 0) 0 else 4,
                        // OpenGL clears on the first step, even with no vertices.
                        .instance_count = if (comptime @hasDecl(GraphicsAPI, "setViewport"))
                            @max(1, bg_rows)
                        else
                            bg_rows,
                    },
                });

                // Kitty images between cell backgrounds and text.
                self.images.draw(
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_below_text,
                );

                // Text.
                pass.step(.{
                    .pipeline = self.shaders.pipelines.cell_text,
                    .uniforms = frame.uniforms.buffer,
                    .buffers = &.{
                        frame.cells.buffer,
                        frame.cells_bg.buffer,
                    },
                    .textures = &.{
                        frame.grayscale,
                        frame.color,
                    },
                    .draw = .{
                        .type = .triangle_strip,
                        .vertex_count = 4,
                        .instance_count = frame.fg_count,
                    },
                });

                // Kitty images in front of text.
                self.images.draw(
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .kitty_above_text,
                );

                // Debug overlay. We do this before any custom shader state
                // because our debug overlay is aligned with the grid.
                if (self.overlay != null) self.images.draw(
                    &self.api,
                    self.shaders.pipelines.image,
                    &pass,
                    .overlay,
                );
            }

            // If we have custom shaders, then we render them.
            if (frame.custom_shader_state) |*state| {
                // Sync our uniforms.
                try state.uniforms.sync(&.{self.custom_shader_uniforms});

                for (self.shaders.post_pipelines, 0..) |pipeline, i| {
                    defer state.swap();

                    var pass = frame_ctx.renderPass(&.{.{
                        .target = if (i < self.shaders.post_pipelines.len - 1)
                            .{ .texture = state.front_texture }
                        else
                            .{ .target = frame.target },
                        .clear_color = .{ 0.0, 0.0, 0.0, 0.0 },
                    }});
                    defer pass.complete();

                    pass.step(.{
                        .pipeline = pipeline,
                        .uniforms = state.uniforms.buffer,
                        .textures = &.{state.back_texture},
                        .samplers = &.{state.sampler},
                        .draw = .{
                            .type = .triangle,
                            .vertex_count = 3,
                        },
                    });
                }
            }

            return false;
        }

        fn rowDamage(self: *const Self, previous: shaderpkg.Uniforms) Damage {
            const current = &self.uniforms;
            var old = previous;
            const cursor_changed = !std.meta.eql(old.cursor_pos, current.cursor_pos) or
                !std.meta.eql(old.cursor_color, current.cursor_color) or
                old.bools.cursor_wide != current.bools.cursor_wide;

            // These uniforms affect text only in the old and new cursor rows.
            old.cursor_pos = current.cursor_pos;
            old.cursor_color = current.cursor_color;
            old.bools.cursor_wide = current.bools.cursor_wide;
            if (!std.meta.eql(old, current.*)) return .full;

            const rows = self.cells.size.rows;
            return self.cells.damageSince(.{
                .height = self.size.screen.height,
                .rows = rows,
                .cell_height = self.grid_metrics.cell_height,
                .padding_top = self.size.padding.top,
                .padding_bottom = self.size.padding.bottom,
                .extend_top = current.padding_extend.up,
                .extend_bottom = current.padding_extend.down,
            }, if (cursor_changed) .{
                if (previous.cursor_pos[1] < rows) previous.cursor_pos[1] else null,
                if (current.cursor_pos[1] < rows) current.cursor_pos[1] else null,
            } else .{ null, null });
        }

        // Callback from the graphics API when a frame is completed.
        pub fn frameCompleted(
            self: *Self,
            health: Health,
        ) void {
            // If our health value hasn't changed, then we do nothing. We don't
            // do a cmpxchg here because strict atomicity isn't important.
            if (self.health.load(.seq_cst) != health) {
                self.health.store(health, .seq_cst);

                // Our health value changed, so we notify the surface so that it
                // can do something about it.
                _ = self.surface_mailbox.push(.{
                    .renderer_health = health,
                }, .{ .forever = {} });
            }

            // Always release our semaphore. The swap chain is
            // guaranteed to exist here: it is only torn down after
            // waiting for all in-flight frames to complete, and this
            // callback is what signals that completion.
            self.swap_chain.?.releaseFrame();
        }

        /// Call this any time the background image path changes.
        ///
        /// Caller must hold the draw mutex.
        fn prepBackgroundImage(self: *Self) !void {
            // Then we try to load the background image if we have a path.
            if (self.config.bg_image) |p| load_background: {
                const path = switch (p) {
                    .required, .optional => |slice| slice,
                };

                // Open the file
                var file = std.Io.Dir.openFileAbsolute(
                    global.io(),
                    path,
                    .{},
                ) catch |err| {
                    log.warn(
                        "error opening background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer file.close(global.io());

                // Read it
                const contents = compat_file.readToEndAlloc(
                    file,
                    self.alloc,
                    std.math.maxInt(u32), // Max size of 4 GiB, for now.
                ) catch |err| {
                    log.warn(
                        "error reading background image file \"{s}\": {}",
                        .{ path, err },
                    );
                    break :load_background;
                };
                defer self.alloc.free(contents);

                // Figure out what type it probably is.
                const file_type = switch (FileType.detect(contents)) {
                    .unknown => FileType.guessFromExtension(
                        std.fs.path.extension(path),
                    ),
                    else => |t| t,
                };

                // Decode it if we know how.
                const image_data = switch (file_type) {
                    .png => try wuffs.png.decode(self.alloc, contents),
                    .jpeg => try wuffs.jpeg.decode(self.alloc, contents),
                    .unknown => {
                        log.warn(
                            "Cannot determine file type for background image file \"{s}\"!",
                            .{path},
                        );
                        break :load_background;
                    },
                    else => |f| {
                        log.warn(
                            "Unsupported file type {} for background image file \"{s}\"!",
                            .{ f, path },
                        );
                        break :load_background;
                    },
                };

                const image: imagepkg.Image = .{
                    .pending = .{
                        .width = image_data.width,
                        .height = image_data.height,
                        .pixel_format = .rgba,
                        .data = image_data.data.ptr,
                    },
                };

                // If we have an existing background image, replace it.
                // Otherwise, set this as our background image directly.
                if (self.bg_image) |*img| {
                    img.markForReplace(self.alloc, image);
                } else {
                    self.bg_image = image;
                }
            } else {
                // If we don't have a background image path, mark our
                // background image for unload if we currently have one.
                if (self.bg_image) |*img| img.markForUnload();
            }
        }

        fn uploadBackgroundImage(self: *Self) !void {
            // Make sure our bg image is uploaded if it needs to be.
            if (self.bg_image) |*bg| {
                if (bg.isUnloading()) {
                    bg.deinit(self.alloc);
                    self.bg_image = null;
                    return;
                }
                if (bg.isPending()) try bg.upload(self.alloc, &self.api);
            }
        }

        /// Update the configuration.
        pub fn changeConfig(self: *Self, config: *DerivedConfig) !void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            // We always redo the font shaper in case font features changed. We
            // could check to see if there was an actual config change but this is
            // easier and rare enough to not cause performance issues.
            {
                var font_shaper = try font.Shaper.init(self.alloc, .{
                    .features = config.font_features.items,
                });
                errdefer font_shaper.deinit();
                self.font_shaper.deinit();
                self.font_shaper = font_shaper;
            }

            // We also need to reset the shaper cache so shaper info
            // from the previous font isn't reused for the new font.
            const font_shaper_cache = font.ShaperCache.init();
            self.font_shaper_cache.deinit(self.alloc);
            self.font_shaper_cache = font_shaper_cache;

            self.frame_dirty = true;
            self.uniforms.min_contrast = config.min_contrast;

            // Set our new color space and blending
            self.uniforms.bools.use_display_p3 = config.colorspace == .@"display-p3";
            self.uniforms.bools.use_linear_blending = config.blending.isLinear();
            self.uniforms.bools.use_linear_correction = config.blending == .@"linear-corrected";

            const bg_image_config_changed =
                self.config.bg_image_fit != config.bg_image_fit or
                self.config.bg_image_position != config.bg_image_position or
                self.config.bg_image_repeat != config.bg_image_repeat or
                self.config.bg_image_opacity != config.bg_image_opacity;

            const bg_image_changed =
                if (self.config.bg_image) |old|
                    if (config.bg_image) |new|
                        !old.equal(new)
                    else
                        true
                else
                    config.bg_image != null;

            const old_blending = self.config.blending;
            const custom_shaders_changed = !self.config.custom_shaders.equal(config.custom_shaders);

            self.config.deinit();
            self.config = config.*;
            self.link_cache.clearMatches(self.alloc);
            self.link_mouse = null;

            // If our background image path changed, prepare the new bg image.
            if (bg_image_changed) try self.prepBackgroundImage();

            // If our background image config changed, update the vertex buffer.
            if (bg_image_config_changed) self.updateBgImageBuffer();

            // Reset our viewport to force a rebuild, in case of a font change.
            self.markDirty();

            const blending_changed = old_blending != config.blending;

            if (blending_changed) {
                // We update our API's blending mode.
                self.api.blending = config.blending;
                // And indicate that we need to reinitialize our shaders.
                self.reinitialize_shaders = true;
                // And indicate that our swap chain targets need to
                // be re-created to account for the new blending mode.
                self.target_config_modified +%= 1;
            }

            if (custom_shaders_changed) {
                self.reinitialize_shaders = true;
            }
        }

        /// Resize the screen.
        pub fn setScreenSize(
            self: *Self,
            size: renderer.Size,
        ) void {
            self.draw_mutex.lockUncancelable(global.io());
            defer self.draw_mutex.unlock(global.io());

            if (!std.meta.eql(self.size, size)) {
                self.frame_dirty = true;
                self.overlay_dirty = true;
            }
            self.size = size;
            self.updateScreenSizeUniforms();

            // Some graphics APIs need to manually update their viewport,
            // like OpenGL. Do so here.
            if (@hasDecl(GraphicsAPI, "setViewport")) {
                // A released context gets its viewport in `ensureContext`.
                const released = if (comptime supports_context_release)
                    self.context_released
                else
                    false;
                if (!released) self.api.setViewport(self.size.screen.width, self.size.screen.height);
            }

            log.debug("screen size size={}", .{size});
        }

        /// Update uniforms that are based on the screen size.
        ///
        /// Caller must hold the draw mutex.
        fn updateScreenSizeUniforms(self: *Self) void {
            const terminal_size = self.size.terminal();

            // Blank space around the grid.
            const blank: renderer.Padding = self.size.screen.blankPadding(
                self.size.padding,
                .{
                    .columns = self.cells.size.columns,
                    .rows = self.cells.size.rows,
                },
                .{
                    .width = self.grid_metrics.cell_width,
                    .height = self.grid_metrics.cell_height,
                },
            ).add(self.size.padding);

            // Setup our uniforms
            self.uniforms.projection_matrix = @bitCast(math.ortho2d(
                -1 * @as(f32, @floatFromInt(self.size.padding.left)),
                @floatFromInt(terminal_size.width + self.size.padding.right),
                @floatFromInt(terminal_size.height + self.size.padding.bottom),
                -1 * @as(f32, @floatFromInt(self.size.padding.top)),
            ));
            self.uniforms.grid_padding = .{
                @floatFromInt(blank.top),
                @floatFromInt(blank.right),
                @floatFromInt(blank.bottom),
                @floatFromInt(blank.left),
            };
            self.uniforms.screen_size = .{
                @floatFromInt(self.size.screen.width),
                @floatFromInt(self.size.screen.height),
            };
        }

        /// Update the background image vertex buffer (CPU-side).
        ///
        /// This should be called if and when configs change that
        /// could affect the background image.
        ///
        /// Caller must hold the draw mutex.
        fn updateBgImageBuffer(self: *Self) void {
            self.bg_image_buffer = .{
                .opacity = self.config.bg_image_opacity,
                .info = .{
                    .position = switch (self.config.bg_image_position) {
                        .@"top-left" => .tl,
                        .@"top-center" => .tc,
                        .@"top-right" => .tr,
                        .@"center-left" => .ml,
                        .@"center-center", .center => .mc,
                        .@"center-right" => .mr,
                        .@"bottom-left" => .bl,
                        .@"bottom-center" => .bc,
                        .@"bottom-right" => .br,
                    },
                    .fit = switch (self.config.bg_image_fit) {
                        .contain => .contain,
                        .cover => .cover,
                        .stretch => .stretch,
                        .none => .none,
                    },
                    .repeat = self.config.bg_image_repeat,
                },
            };
            // Signal that the buffer was modified.
            self.bg_image_buffer_modified +%= 1;
        }

        /// Update custom shader uniforms that depend on terminal state.
        ///
        /// This should be called in `updateFrame` when terminal state changes.
        fn updateCustomShaderUniformsFromState(self: *Self) void {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return;

            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;
            const colors: *const terminal.RenderState.Colors = &self.terminal_state.colors;

            const visible: i32 = @intFromBool(self.terminal_state.cursor.visible);
            const cursor_style: renderer.CursorStyle = .fromTerminal(self.terminal_state.cursor.visual_style);
            const style: i32 = @intCast(@backingInt(cursor_style));
            if (self.terminal_state.dirty != .false or uniforms.current_cursor_style != style) {
                uniforms.previous_cursor_style = uniforms.current_cursor_style;
                uniforms.current_cursor_style = style;
                self.frame_dirty = true;
            }
            if (uniforms.cursor_visible != visible) {
                uniforms.cursor_visible = visible;
                self.frame_dirty = true;
            }

            self.updateShaderColor(&uniforms.background_color, colors.background);
            self.updateShaderColor(&uniforms.foreground_color, colors.foreground);
            if (colors.cursor) |color| self.updateShaderColor(&uniforms.cursor_color, color);

            // Palette and config data only need refreshing on a dirty snapshot.
            if (self.terminal_state.dirty == .false) return;

            // 256-color palette
            for (colors.palette, 0..) |color, i| {
                uniforms.palette[i] = .{
                    @as(f32, @floatFromInt(color.r)) / 255.0,
                    @as(f32, @floatFromInt(color.g)) / 255.0,
                    @as(f32, @floatFromInt(color.b)) / 255.0,
                    1.0,
                };
            }

            // NOTE: the following could be optimized to follow a change in
            // config for a slight optimization however this is only 12 bytes
            // each being updated and likely isn't a cause for concern

            // Cursor text color
            if (self.config.cursor_text) |cursor_text| {
                uniforms.cursor_text = .{
                    @as(f32, @floatFromInt(cursor_text.color.r)) / 255.0,
                    @as(f32, @floatFromInt(cursor_text.color.g)) / 255.0,
                    @as(f32, @floatFromInt(cursor_text.color.b)) / 255.0,
                    1.0,
                };
            }

            // Selection background color
            if (self.config.selection_background) |selection_bg| {
                uniforms.selection_background_color = .{
                    @as(f32, @floatFromInt(selection_bg.color.r)) / 255.0,
                    @as(f32, @floatFromInt(selection_bg.color.g)) / 255.0,
                    @as(f32, @floatFromInt(selection_bg.color.b)) / 255.0,
                    1.0,
                };
            }

            // Selection foreground color
            if (self.config.selection_foreground) |selection_fg| {
                uniforms.selection_foreground_color = .{
                    @as(f32, @floatFromInt(selection_fg.color.r)) / 255.0,
                    @as(f32, @floatFromInt(selection_fg.color.g)) / 255.0,
                    @as(f32, @floatFromInt(selection_fg.color.b)) / 255.0,
                    1.0,
                };
            }
        }

        fn updateShaderColor(self: *Self, uniform: *[4]f32, color: terminal.color.RGB) void {
            const value: [4]f32 = .{
                @as(f32, @floatFromInt(color.r)) / 255.0,
                @as(f32, @floatFromInt(color.g)) / 255.0,
                @as(f32, @floatFromInt(color.b)) / 255.0,
                1.0,
            };
            if (std.meta.eql(uniform.*, value)) return;
            uniform.* = value;
            self.frame_dirty = true;
        }

        /// Update per-frame custom shader uniforms.
        ///
        /// This should be called exactly once per frame, inside `drawFrame`.
        fn updateCustomShaderUniformsForFrame(self: *Self) !void {
            // We only need to do this if we have custom shaders.
            if (!self.has_custom_shaders) return;

            const uniforms: *shadertoy.Uniforms = &self.custom_shader_uniforms;

            const now: std.Io.Timestamp = .now(global.io(), .awake);
            defer self.last_frame_time = now;
            const first_frame_time = self.first_frame_time orelse t: {
                self.first_frame_time = now;
                break :t now;
            };
            const last_frame_time = self.last_frame_time orelse now;

            const since_ns: f32 = @floatFromInt(first_frame_time.durationTo(now).nanoseconds);
            uniforms.time = since_ns / std.time.ns_per_s;

            const delta_ns: f32 = @floatFromInt(last_frame_time.durationTo(now).nanoseconds);
            uniforms.time_delta = delta_ns / std.time.ns_per_s;

            uniforms.frame += 1;

            const screen = self.size.screen;
            const padding = self.size.padding;
            const cell = self.size.cell;

            uniforms.resolution = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
            };
            uniforms.channel_resolution[0] = .{
                @floatFromInt(screen.width),
                @floatFromInt(screen.height),
                1,
                0,
            };

            if (self.cells.getCursorGlyph()) |cursor| {
                const cursor_width: f32 = @floatFromInt(cursor.glyph_size[0]);
                const cursor_height: f32 = @floatFromInt(cursor.glyph_size[1]);

                // Left edge of the cell the cursor is in.
                var pixel_x: f32 = @floatFromInt(
                    cursor.grid_pos[0] * cell.width + padding.left,
                );
                // Top edge, relative to the top of the
                // screen, of the cell the cursor is in.
                var pixel_y: f32 = @floatFromInt(
                    cursor.grid_pos[1] * cell.height + padding.top,
                );

                // If +Y is up in our shaders, we need to flip the coordinate
                // so that it's instead the top edge of the cell relative to
                // the *bottom* of the screen.
                if (!GraphicsAPI.custom_shader_y_is_down) {
                    pixel_y = @as(f32, @floatFromInt(screen.height)) - pixel_y;
                }

                // Add the X bearing to get the -X (left) edge of the cursor.
                pixel_x += @floatFromInt(cursor.bearings[0]);

                // How we deal with the Y bearing depends on which direction
                // is "up", since we want our final `pixel_y` value to be the
                // +Y edge of the cursor.
                if (GraphicsAPI.custom_shader_y_is_down) {
                    // As a reminder, the Y bearing is the distance from the
                    // bottom of the cell to the top of the glyph, so to get
                    // the +Y edge we need to add the cell height, subtract
                    // the Y bearing, and add the glyph height to get the +Y
                    // (bottom) edge of the cursor.
                    pixel_y += @floatFromInt(cell.height);
                    pixel_y -= @floatFromInt(cursor.bearings[1]);
                    pixel_y += @floatFromInt(cursor.glyph_size[1]);
                } else {
                    // If the Y direction is reversed though, we instead want
                    // the *top* edge of the cursor, which means we just need
                    // to subtract the cell height and add the Y bearing.
                    pixel_y -= @floatFromInt(cell.height);
                    pixel_y += @floatFromInt(cursor.bearings[1]);
                }

                const new_cursor: [4]f32 = .{
                    pixel_x,
                    pixel_y,
                    cursor_width,
                    cursor_height,
                };
                const cursor_color: [4]f32 = .{
                    @as(f32, @floatFromInt(cursor.color[0])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[1])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[2])) / 255.0,
                    @as(f32, @floatFromInt(cursor.color[3])) / 255.0,
                };

                const cursor_changed: bool =
                    !std.meta.eql(new_cursor, uniforms.current_cursor) or
                    !std.meta.eql(cursor_color, uniforms.current_cursor_color);

                if (cursor_changed) {
                    uniforms.previous_cursor = uniforms.current_cursor;
                    uniforms.previous_cursor_color = uniforms.current_cursor_color;
                    uniforms.current_cursor = new_cursor;
                    uniforms.current_cursor_color = cursor_color;
                    uniforms.cursor_change_time = uniforms.time;
                }
            }

            // Update focus uniforms
            uniforms.focus = @intFromBool(self.focused);

            // If we need to update the time our focus state changed
            // then update it to our current frame time. This may not be
            // exactly correct since it is frame time, not exact focus
            // time, but focus time on its own isn't exactly correct anyways
            // since it comes async from a message.
            if (self.custom_shader_focused_changed and self.focused) {
                uniforms.time_focus = uniforms.time;
                self.custom_shader_focused_changed = false;
            }
        }

        /// Build the overlay as configured. Returns null if there is no
        /// overlay currently configured.
        fn rebuildOverlay(
            self: *Self,
            features: []const Overlay.Feature,
        ) Overlay.InitError!void {
            const alloc = self.alloc;

            // If we have no features enabled, don't build an overlay.
            // If we had a previous overlay, deallocate it.
            if (features.len == 0) {
                if (self.overlay) |*old| {
                    old.deinit(alloc);
                    self.overlay = null;
                }

                return;
            }

            // If we had a previous overlay, clear it. Otherwise, init.
            const overlay: *Overlay = overlay: {
                if (self.overlay) |*v| existing: {
                    // Verify that our overlay size matches our screen
                    // size as we know it now. If not, deinit and reinit.
                    // Note: these intCasts are always safe because z2d
                    // stores as i32 but we always init with a u32.
                    const width: u32 = @intCast(v.surface.getWidth());
                    const height: u32 = @intCast(v.surface.getHeight());
                    const term_size = self.size.terminal();
                    if (width != term_size.width or
                        height != term_size.height) break :existing;

                    // We also depend on cell size.
                    if (v.cell_size.width != self.size.cell.width or
                        v.cell_size.height != self.size.cell.height) break :existing;

                    // Everything matches, so we can just reset the surface
                    // and redraw.
                    v.reset();
                    break :overlay v;
                }

                // If we reached this point we want to reset our overlay.
                if (self.overlay) |*v| {
                    v.deinit(alloc);
                    self.overlay = null;
                }

                assert(self.overlay == null);
                const new: Overlay = try .init(alloc, self.size);
                self.overlay = new;
                break :overlay &self.overlay.?;
            };
            overlay.applyFeatures(
                alloc,
                &self.terminal_state,
                features,
            );
        }

        const OverlayFeatures = struct {
            items: [@typeInfo(std.meta.Tag(Overlay.Feature)).@"enum".field_names.len]Overlay.Feature = undefined,
            len: usize = 0,

            fn init(features: []const Overlay.Feature) OverlayFeatures {
                var result: OverlayFeatures = .{ .len = features.len };
                @memcpy(result.items[0..features.len], features);
                return result;
            }

            fn slice(self: *const OverlayFeatures) []const Overlay.Feature {
                return self.items[0..self.len];
            }

            fn eql(self: *const OverlayFeatures, other: *const OverlayFeatures) bool {
                if (self.len != other.len) return false;
                for (self.slice(), other.slice()) |a, b| {
                    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
                }
                return true;
            }
        };

        fn cachePreedit(self: *Self, value: ?renderer.State.Preedit) Allocator.Error!bool {
            const incoming: []const renderer.State.Preedit.Codepoint =
                if (value) |preedit| preedit.codepoints else &.{};
            if (incoming.len == self.preedit_text.items.len) equal: {
                for (incoming, self.preedit_text.items) |a, b| {
                    if (!std.meta.eql(a, b)) break :equal;
                }
                return false;
            }

            try self.preedit_text.resize(self.alloc, incoming.len);
            @memcpy(self.preedit_text.items, incoming);
            return true;
        }

        const CursorDescriptor = struct {
            viewport: terminal.RenderState.Cursor.Viewport,
            style: renderer.CursorStyle,
            wide: @FieldType(terminal.page.Cell, "wide"),
            color: terminal.color.RGB,
            text_color: ?terminal.color.RGB,
            alpha: u8,
        };

        fn cursorColor(
            self: *const Self,
            configured: ?configpkg.Config.TerminalColor,
            fallback: terminal.color.RGB,
        ) terminal.color.RGB {
            const color = configured orelse return fallback;
            if (color == .color) return color.color.toTerminalRGB();

            const state = &self.terminal_state;
            const vp = state.cursor.viewport.?;
            const cell = state.row_data.items(.cells)[state.viewportStart() + vp.y].get(vp.x);
            const style: terminal.Style = if (cell.raw.hasStyling()) cell.style else .{};
            const foreground = (color == .@"cell-foreground") != style.flags.inverse;

            return if (foreground)
                style.fg(.{
                    .default = state.colors.foreground,
                    .palette = &state.colors.palette,
                    .bold = self.config.bold_color,
                })
            else
                style.bg(&state.cursor.cell, &state.colors.palette) orelse state.colors.background;
        }

        const PreeditRange = struct {
            y: terminal.size.CellCountInt,
            x: [2]terminal.size.CellCountInt,
            cp_offset: usize,
        };

        /// Convert the terminal state to GPU cells stored in CPU memory. These
        /// are then synced to the GPU in the next frame. This only updates CPU
        /// memory and doesn't touch the GPU.
        ///
        /// This requires the draw mutex.
        ///
        /// Dirty state on terminal state won't be reset by this.
        fn rebuildCells(
            self: *Self,
            preedit: ?renderer.State.Preedit,
            preedit_changed: bool,
            position: ?terminal.Coordinate,
            cursor_style_: ?renderer.CursorStyle,
            links: *const terminal.RenderState.CellSet,
        ) Allocator.Error!void {
            const state: *terminal.RenderState = &self.terminal_state;

            const grid_size_diff =
                self.cells.size.rows != state.rows or
                self.cells.size.columns != state.cols;

            if (grid_size_diff) {
                var new_size = self.cells.size;
                new_size.rows = state.rows;
                new_size.columns = state.cols;
                try self.cells.resize(self.alloc, new_size);

                // Update our uniforms accordingly, otherwise
                // our background cells will be out of place.
                self.uniforms.grid_size = .{ new_size.columns, new_size.rows };
            }

            const rebuild = state.dirty == .full or grid_size_diff;
            const shift = if (rebuild) 0 else state.row_shift;
            if (rebuild) {
                self.cells.reset();
                self.frame_dirty = true;

                // We also reset our padding extension depending on the screen type
                switch (self.config.padding_color) {
                    .background => {},

                    // For extension, assume we are extending in all directions.
                    // For "extend" this may be disabled due to heuristics below.
                    .extend, .@"extend-always" => {
                        self.uniforms.padding_extend = .{
                            .up = true,
                            .down = true,
                            .left = true,
                            .right = true,
                        };
                    },
                }
            }

            // From this point on we never fail. We produce some kind of
            // working terminal state, even if incorrect.
            errdefer comptime unreachable;

            // Get our row data from our state
            const row_data = state.row_data.slice();
            const start = state.viewportStart();
            const row_raws = row_data.items(.raw)[start..][0..state.rows];
            const row_cells = row_data.items(.cells)[start..][0..state.rows];
            const row_dirty = row_data.items(.dirty)[start..][0..state.rows];
            const row_selection = row_data.items(.selection)[start..][0..state.rows];
            const row_highlights = row_data.items(.highlights)[start..][0..state.rows];

            if (shift != 0) {
                self.cells.shiftRows(shift);
                self.frame_dirty = true;

                // An entering viewport row may have been cached as overscan
                // in the snapshot, but the GPU cell buffer only holds the viewport.
                const amount = @abs(shift);
                @memset(if (shift < 0) row_dirty[row_dirty.len - amount ..] else row_dirty[0..amount], true);
            }

            // A moved edge may not need glyphs rebuilt, but it still
            // determines whether its background fills the vertical padding.
            if (self.config.padding_color == .extend and row_cells.len != 0) {
                if (rebuild or shift != 0 or row_dirty[0]) {
                    self.uniforms.padding_extend.up = self.extendPadding(row_raws[0], row_cells[0]);
                }
                const last = row_cells.len - 1;
                if (last != 0 and (rebuild or shift != 0 or row_dirty[last])) {
                    self.uniforms.padding_extend.down = self.extendPadding(row_raws[last], row_cells[last]);
                }
            }

            // Cursor shaping and IME paint are tied to rows, not to a
            // full viewport rebuild. A hidden sprite does not affect shaping.
            if (self.config.font_shaping_break.cursor) {
                const before = if (self.cursor_position) |p| shiftedPosition(p, shift, row_dirty.len) else null;
                invalidatePosition(row_dirty, before, position, false);
            }
            self.cursor_position = position;

            const preedit_position = if (preedit != null) position else null;
            const preedit_before = if (self.preedit_position) |p| shiftedPosition(p, shift, row_dirty.len) else null;
            invalidatePosition(row_dirty, preedit_before, preedit_position, preedit_changed);
            self.preedit_position = preedit_position;

            const descriptor: ?CursorDescriptor = cursor: {
                if (preedit != null) break :cursor null;
                const style = cursor_style_ orelse break :cursor null;
                const viewport = state.cursor.viewport orelse break :cursor null;
                break :cursor .{
                    .viewport = viewport,
                    .style = style,
                    .wide = state.cursor.cell.wide,
                    .color = state.colors.cursor orelse
                        self.cursorColor(self.config.cursor_color, state.colors.foreground),
                    .text_color = if (style == .block)
                        self.cursorColor(self.config.cursor_text, state.colors.background)
                    else
                        null,
                    .alpha = if (self.focused)
                        @intFromFloat(@ceil(255 * self.config.cursor_opacity))
                    else
                        255,
                };
            };
            const update_cursor = rebuild or !std.meta.eql(self.cursor_descriptor, descriptor) or
                (descriptor != null and self.cells.getCursorGlyph() == null);

            // If our cell contents buffer is shorter than the screen viewport,
            // we render the rows that fit, starting from the bottom. If instead
            // the viewport is shorter than the cell contents buffer, we align
            // the top of the viewport with the top of the contents buffer.
            const row_len: usize = @min(
                state.rows,
                self.cells.size.rows,
            );

            // Determine our x/y range for preedit. We don't want to render anything
            // here because we will render the preedit separately.
            const preedit_range: ?PreeditRange = if (preedit) |preedit_v| preedit: {
                // We base the preedit on the position of the cursor in the
                // viewport. If the cursor isn't visible in the viewport we
                // don't show it.
                const cursor_vp = state.cursor.viewport orelse
                    break :preedit null;

                // If our preedit row isn't dirty then we don't need the
                // preedit range. This also avoids an issue later where we
                // unconditionally add preedit cells when this is set.
                if (!rebuild and !row_dirty[cursor_vp.y]) break :preedit null;

                const range = preedit_v.range(
                    cursor_vp.x,
                    state.cols - 1,
                );
                break :preedit .{
                    .y = @intCast(cursor_vp.y),
                    .x = .{ range.start, range.end },
                    .cp_offset = range.cp_offset,
                };
            } else null;

            const hovered_links = if (links.count() == 0) null else links;
            var preedit_old_fg_len: ?usize = null;
            for (
                0..,
                row_cells[0..row_len],
                row_dirty[0..row_len],
                row_selection[0..row_len],
                row_highlights[0..row_len],
            ) |y_usize, *cells, *dirty, selection, *highlights| {
                const y: terminal.size.CellCountInt = @intCast(y_usize);

                const old_fg_len = if (!rebuild) old_len: {
                    // Only rebuild if we are doing a full rebuild or this row is dirty.
                    if (!dirty.*) continue;

                    const len = self.cells.fg_rows[y_usize + 1].items.len;
                    self.cells.clear(y);
                    break :old_len len;
                } else 0;

                dirty.* = false;
                self.frame_dirty = true;

                self.rebuildRow(
                    y,
                    cells,
                    preedit_range,
                    selection,
                    highlights,
                    hovered_links,
                ) catch |err| {
                    // This should never happen except under exceptional
                    // scenarios. In this case, we don't want to corrupt
                    // our render state so just clear this row and keep
                    // trying to finish it out.
                    log.warn("error building row y={} err={}", .{ y, err });
                    self.cells.clear(y);
                };

                if (!rebuild) {
                    if (preedit_range != null and preedit_range.?.y == y) {
                        preedit_old_fg_len = old_fg_len;
                    } else {
                        self.cells.rowRebuilt(y, old_fg_len);
                    }
                }
            }

            // Setup our cursor rendering information.
            if (update_cursor) cursor: {
                self.frame_dirty = true;
                self.cursor_descriptor = descriptor;

                var glyph: ?shaderpkg.CellText = null;
                defer self.cells.setCursor(glyph, cursor_style_);
                self.uniforms.cursor_pos = .{
                    std.math.maxInt(u16),
                    std.math.maxInt(u16),
                };

                const d = descriptor orelse break :cursor;
                glyph = self.renderCursor(&state.cursor, d.style, d.color, d.alpha);

                // The text shader only recolors cells under a block cursor.
                if (d.text_color) |text_color| {
                    const wide = d.wide;

                    self.uniforms.cursor_pos = .{
                        // If we are a spacer tail of a wide cell, our cursor needs
                        // to move back one cell. The saturate is to ensure we don't
                        // overflow but this shouldn't happen with well-formed input.
                        switch (wide) {
                            .narrow, .spacer_head, .wide => d.viewport.x,
                            .spacer_tail => d.viewport.x -| 1,
                        },
                        d.viewport.y,
                    };

                    self.uniforms.bools.cursor_wide = switch (wide) {
                        .narrow, .spacer_head => false,
                        .wide, .spacer_tail => true,
                    };

                    self.uniforms.cursor_color = .{ text_color.r, text_color.g, text_color.b, 255 };
                }
            }

            // Setup our preedit text.
            if (preedit) |preedit_v| preedit: {
                const range = preedit_range orelse break :preedit;
                var x = range.x[0];
                for (preedit_v.codepoints[range.cp_offset..]) |cp| {
                    self.addPreeditCell(
                        cp,
                        .{ .x = x, .y = range.y },
                        state.colors.foreground,
                    ) catch |err| {
                        log.warn("error building preedit cell, will be invalid x={} y={}, err={}", .{
                            x,
                            range.y,
                            err,
                        });
                    };

                    x += if (cp.wide) 2 else 1;
                }
                if (preedit_old_fg_len) |old_len| self.cells.rowRebuilt(range.y, old_len);
            }
        }

        fn extendPadding(
            self: *const Self,
            row: terminal.page.Row,
            cells: std.MultiArrayList(terminal.RenderState.Cell),
        ) bool {
            const slice = cells.slice();
            return !rowNeverExtendBg(
                row,
                slice.items(.raw),
                slice.items(.style),
                &self.terminal_state.colors.palette,
                self.terminal_state.colors.background,
            );
        }

        fn rebuildRow(
            self: *Self,
            y: terminal.size.CellCountInt,
            cells: *std.MultiArrayList(terminal.RenderState.Cell),
            preedit_range: ?PreeditRange,
            selection: ?[2]terminal.size.CellCountInt,
            highlights: *const std.ArrayList(terminal.RenderState.Highlight),
            links: ?*const terminal.RenderState.CellSet,
        ) !void {
            const state = &self.terminal_state;

            // If our viewport is wider than our cell contents buffer,
            // we still only process cells up to the width of the buffer.
            const cells_slice = cells.slice();
            const cells_len = @min(cells_slice.len, self.cells.size.columns);
            const cells_raw = cells_slice.items(.raw);
            const cells_style = cells_slice.items(.style);

            // Iterator of runs for shaping.
            var run_iter_opts: font.shape.RunOptions = .{
                .grid = self.font_grid,
                .lookup_cache = &self.font_lookup_cache,
                .cells = cells_slice,
                .selection = if (selection) |s| s else null,

                // We want to do font shaping as long as the cursor is
                // visible on this viewport.
                .cursor_x = cursor_x: {
                    const vp = state.cursor.viewport orelse break :cursor_x null;
                    if (vp.y != y) break :cursor_x null;
                    break :cursor_x vp.x;
                },
            };
            run_iter_opts.applyBreakConfig(self.config.font_shaping_break);
            var run_iter = self.font_shaper.runIterator(run_iter_opts);
            var shaper_run: ?font.shape.TextRun = try run_iter.next(self.alloc);
            var shaper_cells: ?[]const font.shape.Cell = null;
            var shaper_cells_i: usize = 0;

            for (
                0..,
                cells_raw[0..cells_len],
                cells_style[0..cells_len],
            ) |x, *cell, *managed_style| {
                // If this cell falls within our preedit range then we
                // skip this because preedits are setup separately.
                if (preedit_range) |range| preedit: {
                    // We're not on the preedit line, no actions necessary.
                    if (range.y != y) break :preedit;
                    // We're before the preedit range, no actions necessary.
                    if (x < range.x[0]) break :preedit;
                    // We're in the preedit range, skip this cell.
                    if (x <= range.x[1]) continue;
                    // After exiting the preedit range we need to catch
                    // the run position up because of the missed cells.
                    // In all other cases, no action is necessary.
                    if (x != range.x[1] + 1) break :preedit;

                    // Step the run iterator until we find a run that ends
                    // after the current cell, which will be the soonest run
                    // that might contain glyphs for our cell.
                    while (shaper_run) |run| {
                        if (run.offset + run.cells > x) break;
                        shaper_run = try run_iter.next(self.alloc);
                        shaper_cells = null;
                        shaper_cells_i = 0;
                    }

                    const run = shaper_run orelse break :preedit;

                    // If we haven't shaped this run, do so now.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    // Advance our index until we reach or pass
                    // our current x position in the shaper cells.
                    const shaper_cells_unwrapped = shaper_cells.?;
                    while (run.offset + shaper_cells_unwrapped[shaper_cells_i].x < x) {
                        shaper_cells_i += 1;
                    }
                }

                const wide = cell.wide;
                const style: terminal.Style = if (cell.hasStyling())
                    managed_style.*
                else
                    .{};

                // True if this cell is selected
                const selected: enum {
                    false,
                    selection,
                    search,
                    search_selected,
                } = selected: {
                    // Order below matters for precedence.

                    // Selection should take the highest precedence.
                    const x_compare = if (wide == .spacer_tail)
                        x -| 1
                    else
                        x;
                    if (selection) |sel| {
                        if (x_compare >= sel[0] and
                            x_compare <= sel[1]) break :selected .selection;
                    }

                    // If we're highlighted, then we're selected. In the
                    // future we want to use a different style for this
                    // but this to get started.
                    for (highlights.items) |hl| {
                        if (x_compare >= hl.range[0] and
                            x_compare <= hl.range[1])
                        {
                            const tag: HighlightTag = @fromBackingInt(hl.tag);
                            break :selected switch (tag) {
                                .search_match => .search,
                                .search_match_selected => .search_selected,
                            };
                        }
                    }

                    break :selected .false;
                };

                // The `_style` suffixed values are the colors based on
                // the cell style (SGR), before applying any additional
                // configuration, inversions, selections, etc.
                const bg_style = style.bg(
                    cell,
                    &state.colors.palette,
                );
                const fg_style = style.fg(.{
                    .default = state.colors.foreground,
                    .palette = &state.colors.palette,
                    .bold = self.config.bold_color,
                });

                // The final background color for the cell.
                const bg = switch (selected) {
                    // If we have an explicit selection background color
                    // specified in the config, use that.
                    //
                    // If no configuration, then our selection background
                    // is our foreground color.
                    .selection => if (self.config.selection_background) |v| switch (v) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    } else state.colors.foreground,

                    .search => switch (self.config.search_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    .search_selected => switch (self.config.search_selected_background) {
                        .color => |color| color.toTerminalRGB(),
                        .@"cell-foreground" => if (style.flags.inverse) bg_style else fg_style,
                        .@"cell-background" => if (style.flags.inverse) fg_style else bg_style,
                    },

                    // Not selected
                    .false => if (style.flags.inverse != isCovering(cell.codepoint()))
                        // Two cases cause us to invert (use the fg color as the bg)
                        // - The "inverse" style flag.
                        // - A "covering" glyph; we use fg for bg in that
                        //   case to help make sure that padding extension
                        //   works correctly.
                        //
                        // If one of these is true (but not the other)
                        // then we use the fg style color for the bg.
                        fg_style
                    else
                        // Otherwise they cancel out.
                        bg_style,
                };

                const fg = fg: {
                    // Our happy-path non-selection background color
                    // is our style or our configured defaults.
                    const final_bg = bg_style orelse state.colors.background;

                    // Whether we need to use the bg color as our fg color:
                    // - Cell is selected, inverted, and set to cell-foreground
                    // - Cell is selected, not inverted, and set to cell-background
                    // - Cell is inverted and not selected
                    break :fg switch (selected) {
                        .selection => if (self.config.selection_foreground) |v| switch (v) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        } else state.colors.background,

                        .search => switch (self.config.search_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .search_selected => switch (self.config.search_selected_foreground) {
                            .color => |color| color.toTerminalRGB(),
                            .@"cell-foreground" => if (style.flags.inverse) final_bg else fg_style,
                            .@"cell-background" => if (style.flags.inverse) fg_style else final_bg,
                        },

                        .false => if (style.flags.inverse)
                            final_bg
                        else
                            fg_style,
                    };
                };

                // Foreground alpha for this cell.
                const alpha: u8 = if (style.flags.faint) self.config.faint_opacity else 255;

                // Set the cell's background color.
                {
                    const rgb = bg orelse state.colors.background;

                    // Determine our background alpha. If we have transparency configured
                    // then this is dynamic depending on some situations. This is all
                    // in an attempt to make transparency look the best for various
                    // situations. See inline comments.
                    const bg_alpha: u8 = bg_alpha: {
                        const default: u8 = 255;

                        // Cells that are selected should be fully opaque.
                        if (selected != .false) break :bg_alpha default;

                        // Cells that are reversed should be fully opaque.
                        if (style.flags.inverse) break :bg_alpha default;

                        // If the user requested to have opacity on all cells, apply it.
                        if (self.config.background_opacity_cells and bg_style != null) {
                            var opacity: f64 = @floatFromInt(default);
                            opacity *= self.config.background_opacity;
                            break :bg_alpha @intFromFloat(opacity);
                        }

                        // Cells that have an explicit bg color should be fully opaque.
                        if (bg_style != null) break :bg_alpha default;

                        // Otherwise, we won't draw the bg for this cell,
                        // we'll let the already-drawn background color
                        // show through.
                        break :bg_alpha 0;
                    };

                    self.cells.bgCell(y, x).* = .{
                        rgb.r, rgb.g, rgb.b, bg_alpha,
                    };
                }

                // If the invisible flag is set on this cell then we
                // don't need to render any foreground elements, so
                // we just skip all glyphs with this x coordinate.
                //
                // NOTE: This behavior matches xterm. Some other terminal
                // emulators, e.g. Alacritty, still render text decorations
                // and only make the text itself invisible. The decision
                // has been made here to match xterm's behavior for this.
                if (style.flags.invisible) {
                    continue;
                }

                // Give links a single underline, unless they already have
                // an underline, in which case use a double underline to
                // distinguish them.
                const underline: terminal.Attribute.Underline = underline: {
                    if (links != null and links.?.contains(.{
                        .x = @intCast(x),
                        .y = @intCast(y),
                    })) {
                        break :underline if (style.flags.underline == .single)
                            .double
                        else
                            .single;
                    }
                    break :underline style.flags.underline;
                };

                // We draw underlines first so that they layer underneath text.
                // This improves readability when a colored underline is used
                // which intersects parts of the text (descenders).
                if (underline != .none) self.addUnderline(
                    @intCast(x),
                    @intCast(y),
                    underline,
                    style.underlineColor(&state.colors.palette) orelse fg,
                    alpha,
                ) catch |err| {
                    log.warn(
                        "error adding underline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                if (style.flags.overline) self.addOverline(@intCast(x), @intCast(y), fg, alpha) catch |err| {
                    log.warn(
                        "error adding overline to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };

                // If we're at or past the end of our shaper run then
                // we need to get the next run from the run iterator.
                if (shaper_cells != null and shaper_cells_i >= shaper_cells.?.len) {
                    shaper_run = try run_iter.next(self.alloc);
                    shaper_cells = null;
                    shaper_cells_i = 0;
                }

                if (shaper_run) |run| glyphs: {
                    // If we haven't shaped this run yet, do so.
                    shaper_cells = shaper_cells orelse
                        // Try to read the cells from the shaping cache if we can.
                        self.font_shaper_cache.get(run) orelse
                        cache: {
                            // Otherwise we have to shape them.
                            const new_cells = try self.font_shaper.shape(run);

                            // Try to cache them. If caching fails for any reason we
                            // continue because it is just a performance optimization,
                            // not a correctness issue.
                            self.font_shaper_cache.put(
                                self.alloc,
                                run,
                                new_cells,
                            ) catch |err| {
                                log.warn(
                                    "error caching font shaping results err={}",
                                    .{err},
                                );
                            };

                            // The cells we get from direct shaping are always owned
                            // by the shaper and valid until the next shaping call so
                            // we can safely use them.
                            break :cache new_cells;
                        };

                    const shaped_cells = shaper_cells orelse break :glyphs;

                    // If there are no shaper cells for this run, ignore it.
                    // This can occur for runs of empty cells, and is fine.
                    if (shaped_cells.len == 0) break :glyphs;

                    // If we encounter a shaper cell to the left of the current
                    // cell then we have some problems. This logic relies on x
                    // position monotonically increasing.
                    assert(run.offset + shaped_cells[shaper_cells_i].x >= x);

                    // NOTE: An assumption is made here that a single cell will never
                    // be present in more than one shaper run. If that assumption is
                    // violated, this logic breaks.

                    while (shaper_cells_i < shaped_cells.len and
                        run.offset + shaped_cells[shaper_cells_i].x == x) : ({
                        shaper_cells_i += 1;
                    }) {
                        self.addGlyph(
                            @intCast(x),
                            @intCast(y),
                            state.cols,
                            cells_raw,
                            shaped_cells[shaper_cells_i],
                            shaper_run.?,
                            fg,
                            alpha,
                        ) catch |err| {
                            log.warn(
                                "error adding glyph to cell, will be invalid x={} y={}, err={}",
                                .{ x, y, err },
                            );
                        };
                    }
                }

                // Finally, draw a strikethrough if necessary.
                if (style.flags.strikethrough) self.addStrikethrough(
                    @intCast(x),
                    @intCast(y),
                    fg,
                    alpha,
                ) catch |err| {
                    log.warn(
                        "error adding strikethrough to cell, will be invalid x={} y={}, err={}",
                        .{ x, y, err },
                    );
                };
            }
        }

        /// Add an underline decoration to the specified cell
        fn addUnderline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            style: terminal.Attribute.Underline,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const sprite: font.Sprite = switch (style) {
                .none => unreachable,
                .single => .underline,
                .double => .underline_double,
                .dotted => .underline_dotted,
                .dashed => .underline_dashed,
                .curly => .underline_curly,
            };

            const render = try self.font_lookup_cache.renderGlyph(
                self.font_grid,
                self.alloc,
                font.sprite_index,
                @backingInt(sprite),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .underline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a overline decoration to the specified cell
        fn addOverline(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_lookup_cache.renderGlyph(
                self.font_grid,
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.overline),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .overline, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        /// Add a strikethrough decoration to the specified cell
        fn addStrikethrough(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const render = try self.font_lookup_cache.renderGlyph(
                self.font_grid,
                self.alloc,
                font.sprite_index,
                @backingInt(font.Sprite.strikethrough),
                .{
                    .cell_width = 1,
                    .grid_metrics = self.grid_metrics,
                },
            );

            try self.cells.add(self.alloc, .strikethrough, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });
        }

        // Add a glyph to the specified cell.
        fn addGlyph(
            self: *Self,
            x: terminal.size.CellCountInt,
            y: terminal.size.CellCountInt,
            cols: usize,
            cell_raws: []const terminal.page.Cell,
            shaper_cell: font.shape.Cell,
            shaper_run: font.shape.TextRun,
            color: terminal.color.RGB,
            alpha: u8,
        ) !void {
            const cell = cell_raws[x];
            const cp = cell.codepoint();

            // Render
            const render = try self.font_lookup_cache.renderGlyph(
                self.font_grid,
                self.alloc,
                shaper_run.font_index,
                shaper_cell.glyph_index,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                    .cell_width = cell.gridWidth(),
                    // If there's no Nerd Font constraint for this codepoint
                    // then, if it's a symbol, we constrain it to fit inside
                    // its cell(s), we don't modify the alignment at all.
                    .constraint = getConstraint(cp) orelse
                        if (cellpkg.isSymbol(cp)) .{
                            .size = .fit,
                        } else .none,
                    .constraint_width = constraintWidth(
                        cell_raws,
                        x,
                        cols,
                    ),
                },
            );

            // If the glyph is 0 width or height, it will be invisible
            // when drawn, so don't bother adding it to the buffer.
            if (render.glyph.width == 0 or render.glyph.height == 0) {
                return;
            }

            try self.cells.add(self.alloc, .text, .{
                .atlas = switch (render.presentation) {
                    .emoji => .color,
                    .text => .grayscale,
                },
                .bools = .{ .no_min_contrast = noMinContrast(cp) },
                .grid_pos = .{ @intCast(x), @intCast(y) },
                .color = .{ color.r, color.g, color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x + shaper_cell.x_offset),
                    @intCast(render.glyph.offset_y + shaper_cell.y_offset),
                },
            });
        }

        fn renderCursor(
            self: *Self,
            cursor_state: *const terminal.RenderState.Cursor,
            cursor_style: renderer.CursorStyle,
            cursor_color: terminal.color.RGB,
            alpha: u8,
        ) ?shaderpkg.CellText {
            const cursor_vp = cursor_state.viewport orelse return null;

            // Add the cursor. We render the cursor over the wide character if
            // we're on the wide character tail.
            const wide, const x = cell: {
                // The cursor goes over the screen cursor position.
                if (!cursor_vp.wide_tail) break :cell .{
                    cursor_state.cell.wide == .wide,
                    cursor_vp.x,
                };

                // If we're part of a wide character, we move the cursor back
                // to the actual character.
                break :cell .{ true, cursor_vp.x - 1 };
            };

            const render = switch (cursor_style) {
                .block,
                .block_hollow,
                .bar,
                .underline,
                => render: {
                    const sprite: font.Sprite = switch (cursor_style) {
                        .block => .cursor_rect,
                        .block_hollow => .cursor_hollow_rect,
                        .bar => .cursor_bar,
                        .underline => .cursor_underline,
                        .lock => unreachable,
                    };

                    break :render self.font_lookup_cache.renderGlyph(
                        self.font_grid,
                        self.alloc,
                        font.sprite_index,
                        @backingInt(sprite),
                        .{
                            .cell_width = if (wide) 2 else 1,
                            .grid_metrics = self.grid_metrics,
                        },
                    ) catch |err| {
                        log.warn("error rendering cursor glyph err={}", .{err});
                        return null;
                    };
                },

                .lock => self.font_grid.renderCodepoint(
                    self.alloc,
                    0xF023, // lock symbol
                    .regular,
                    .text,
                    .{
                        .cell_width = if (wide) 2 else 1,
                        .grid_metrics = self.grid_metrics,
                    },
                ) catch |err| {
                    log.warn("error rendering cursor glyph err={}", .{err});
                    return null;
                } orelse {
                    // This should never happen because we embed nerd
                    // fonts so we just log and return instead of fallback.
                    log.warn("failed to find lock symbol for cursor codepoint=0xF023", .{});
                    return null;
                },
            };

            return .{
                .atlas = .grayscale,
                .bools = .{ .is_cursor_glyph = true },
                .grid_pos = .{ x, cursor_vp.y },
                .color = .{ cursor_color.r, cursor_color.g, cursor_color.b, alpha },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            };
        }

        fn addPreeditCell(
            self: *Self,
            cp: renderer.State.Preedit.Codepoint,
            coord: terminal.Coordinate,
            screen_fg: terminal.color.RGB,
        ) !void {
            // Render the glyph for our preedit text
            const render_ = self.font_grid.renderCodepoint(
                self.alloc,
                @intCast(cp.codepoint),
                .regular,
                .text,
                .{
                    .grid_metrics = self.grid_metrics,
                    .thicken = self.config.font_thicken,
                    .thicken_strength = self.config.font_thicken_strength,
                },
            ) catch |err| {
                log.warn("error rendering preedit glyph err={}", .{err});
                return;
            };
            const render = render_ orelse {
                log.warn("failed to find font for preedit codepoint={X}", .{cp.codepoint});
                return;
            };

            // Add our text
            try self.cells.add(self.alloc, .text, .{
                .atlas = .grayscale,
                .grid_pos = .{ @intCast(coord.x), @intCast(coord.y) },
                .color = .{ screen_fg.r, screen_fg.g, screen_fg.b, 255 },
                .glyph_pos = .{ render.glyph.atlas_x, render.glyph.atlas_y },
                .glyph_size = .{ render.glyph.width, render.glyph.height },
                .bearings = .{
                    @intCast(render.glyph.offset_x),
                    @intCast(render.glyph.offset_y),
                },
            });

            // Add underline
            try self.addUnderline(@intCast(coord.x), @intCast(coord.y), .single, screen_fg, 255);
            if (cp.wide and coord.x < self.cells.size.columns - 1) {
                try self.addUnderline(@intCast(coord.x + 1), @intCast(coord.y), .single, screen_fg, 255);
            }
        }

        /// Sync the atlas data to the given texture. This copies the bytes
        /// associated with the atlas to the given texture. If the atlas no
        /// longer fits into the texture, the texture will be resized.
        /// Report a replacement or full upload, so retained draws can be reset.
        fn syncAtlasTexture(
            self: *const Self,
            atlas: *const font.Atlas,
            texture: *Texture,
            synced: *?usize,
        ) !bool {
            if (synced.*) |generation| {
                if (atlas.modified.load(.monotonic) == generation) return false;
            }

            self.font_grid.lock.lockSharedUncancelable(global.io());
            defer self.font_grid.lock.unlockShared(global.io());

            const generation = atlas.modified.load(.monotonic);
            const grow = atlas.size > texture.width;
            const region = atlas.dirtyRegionSince(if (grow) null else synced.*);
            if (region) |r| {
                errdefer synced.* = null;
                const offset = (@as(usize, r.y) * atlas.size + r.x) * atlas.format.depth();
                if (grow) {
                    const new = try self.api.initAtlasTexture(atlas);
                    errdefer new.deinit();
                    try new.replaceRegionStrided(r.x, r.y, r.width, r.height, atlas.size, atlas.data[offset..]);
                    texture.deinit();
                    texture.* = new;
                } else {
                    try texture.replaceRegionStrided(r.x, r.y, r.width, r.height, atlas.size, atlas.data[offset..]);
                }
            }
            synced.* = generation;
            return grow or if (region) |r|
                r.width == atlas.size and r.height == atlas.size
            else
                false;
        }
    };
}
