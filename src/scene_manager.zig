const std = @import("std");
const ash = @import("ash");

const Allocator = std.mem.Allocator;

const Engine = @import("engine.zig").Engine;
const Scene = @import("scene.zig").Scene;
const Renderer = @import("scene.zig").Renderer;
const ActionMap = @import("actions.zig").ActionMap;
const max_sub_steps = @import("engine.zig").max_sub_steps;
const sdl_input = @import("sdl_input.zig");

const SceneRegistration = struct {
    id: []const u8,
    scene: Scene,
    renderer: Renderer,
    routes: std.StringHashMapUnmanaged([]const u8) = .empty,
    loaded: bool = false,
    renderer_once_ready: bool = false,
    renderer_sized_ready: bool = false,
};

/// SceneManager owns scene registration, lifecycle and event-based routing.
/// It also doubles as the renderer that ash.Session drives — the createOnce/
/// createSized/destroySized/destroyOnce/draw methods are the contract Session
/// expects via duck typing.
pub const SceneManager = struct {
    allocator: Allocator,
    engine: *Engine,
    scenes: std.StringHashMapUnmanaged(*SceneRegistration) = .empty,
    current: ?*SceneRegistration = null,
    pending_event: ?[]u8 = null,
    close_requested: bool = false,
    enter_pending: bool = false,

    pub fn init(allocator: Allocator, engine: *Engine) SceneManager {
        return .{ .allocator = allocator, .engine = engine };
    }

    pub fn deinit(self: *SceneManager) void {
        // The scenes themselves may be gone already, see `run`.
        var it = self.scenes.iterator();
        while (it.next()) |entry| {
            const reg = entry.value_ptr.*;

            var rit = reg.routes.iterator();
            while (rit.next()) |route| {
                self.allocator.free(route.key_ptr.*);
                self.allocator.free(route.value_ptr.*);
            }
            reg.routes.deinit(self.allocator);

            self.allocator.free(reg.id);
            self.allocator.destroy(reg);
        }
        self.scenes.deinit(self.allocator);

        if (self.pending_event) |ev| {
            self.allocator.free(ev);
            self.pending_event = null;
        }
    }

    pub fn register(self: *SceneManager, id: []const u8, scene: Scene) !void {
        if (id.len == 0) return error.EmptySceneID;
        if (self.scenes.contains(id)) return error.SceneAlreadyRegistered;

        const reg = try self.allocator.create(SceneRegistration);
        errdefer self.allocator.destroy(reg);

        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);

        reg.* = .{
            .id = id_copy,
            .scene = scene,
            .renderer = scene.renderer(),
        };
        try self.scenes.put(self.allocator, id_copy, reg);
    }

    pub fn bind(self: *SceneManager, from_scene_id: []const u8, event: []const u8, to_scene_id: []const u8) !void {
        if (from_scene_id.len == 0 or event.len == 0 or to_scene_id.len == 0) {
            return error.InvalidBindArguments;
        }
        const from_reg = self.scenes.get(from_scene_id) orelse return error.UnknownFromScene;
        if (!self.scenes.contains(to_scene_id)) return error.UnknownToScene;

        const event_copy = try self.allocator.dupe(u8, event);
        errdefer self.allocator.free(event_copy);
        const target_copy = try self.allocator.dupe(u8, to_scene_id);
        errdefer self.allocator.free(target_copy);

        try from_reg.routes.put(self.allocator, event_copy, target_copy);
    }

    pub fn emit(self: *SceneManager, event: []const u8) void {
        if (event.len == 0) return;
        if (self.pending_event) |existing| self.allocator.free(existing);
        self.pending_event = self.allocator.dupe(u8, event) catch return;
    }

    pub fn requestClose(self: *SceneManager) void {
        if (self.pending_event) |existing| {
            self.allocator.free(existing);
            self.pending_event = null;
        }
        self.close_requested = true;
    }

    /// Runs until the application is closed. The registered scenes must stay
    /// valid during this call only: whether it succeeds or fails, they are
    /// exited and unloaded when it returns and not used any more.
    pub fn run(self: *SceneManager, start_scene_id: []const u8) !void {
        defer self.releaseScenes();
        try self.prepareStart(start_scene_id);
        try self.engine.session.run(self);
    }

    /// Exits the current scene and unloads all of them.
    fn releaseScenes(self: *SceneManager) void {
        if (self.current) |reg| {
            reg.scene.exit(self.engine);
            self.current = null;
        }
        var it = self.scenes.iterator();
        while (it.next()) |entry| {
            const reg = entry.value_ptr.*;
            self.destroyRenderer(reg);
            if (!reg.loaded) continue;
            reg.scene.unload(self.engine);
            reg.loaded = false;
        }
    }

    fn prepareStart(self: *SceneManager, id: []const u8) !void {
        const reg = self.scenes.get(id) orelse return error.UnknownScene;
        try self.ensureSceneLoaded(reg);
        self.current = reg;
        self.enter_pending = true;
    }

    fn ensureSceneLoaded(self: *SceneManager, reg: *SceneRegistration) !void {
        if (reg.loaded) return;
        try reg.scene.load(self.engine);
        reg.loaded = true;
    }

    fn ensureRendererOnce(self: *SceneManager, reg: *SceneRegistration, session: *ash.Session) !void {
        _ = self;
        if (reg.renderer_once_ready) return;
        try reg.renderer.createOnce(session);
        reg.renderer_once_ready = true;
    }

    fn ensureRendererSized(self: *SceneManager, reg: *SceneRegistration, session: *ash.Session, extent: ash.vk.Extent2D) !void {
        _ = self;
        if (reg.renderer_sized_ready) return;
        try reg.renderer.createSized(session, extent);
        reg.renderer_sized_ready = true;
    }

    fn destroyRendererSized(self: *SceneManager, reg: *SceneRegistration) void {
        _ = self;
        if (!reg.renderer_sized_ready) return;
        reg.renderer.destroySized();
        reg.renderer_sized_ready = false;
    }

    fn destroyRenderer(self: *SceneManager, reg: *SceneRegistration) void {
        self.destroyRendererSized(reg);
        if (reg.renderer_once_ready) {
            reg.renderer.destroyOnce();
            reg.renderer_once_ready = false;
        }
    }

    fn ensureCurrentEntered(self: *SceneManager) !void {
        if (self.current == null or !self.enter_pending) return;
        self.engine.resetSceneClock();
        try self.current.?.scene.enter(self.engine);
        self.enter_pending = false;
    }

    fn updateActions(self: *SceneManager) !void {
        if (self.current == null) {
            self.engine.actions.clear();
            return;
        }
        // Poll SDL into Input first so the action update sees fresh state.
        // Android has no SDL; touch/key input would be wired through the
        // AndroidHost event loop instead (not yet implemented for actions).
        if (!ash.is_android) {
            if (self.engine.host.window != null) {
                sdl_input.poll(&self.engine.input, self.current.?.scene.actions());
            }
        }
        try self.engine.actions.update(&self.engine.input, self.current.?.scene.actions());
    }

    fn consumePendingEvent(self: *SceneManager) ?[]u8 {
        const ev = self.pending_event orelse return null;
        self.pending_event = null;
        return ev;
    }

    fn transitionFromCurrent(self: *SceneManager, session: *ash.Session) !void {
        const from = self.current orelse return;

        const ev = self.consumePendingEvent();
        if (ev == null) {
            if (self.close_requested) {
                self.close_requested = false;
                session.requestClose();
            }
            return;
        }
        defer self.allocator.free(ev.?);

        const target = from.routes.get(ev.?) orelse return error.NoRouteBound;

        from.scene.exit(self.engine);
        self.destroyRendererSized(from);

        const next = self.scenes.get(target) orelse return error.UnknownScene;
        try self.ensureSceneLoaded(next);
        try self.ensureRendererOnce(next, session);
        if (session.swapchain) |sc| {
            try self.ensureRendererSized(next, session, sc.extent);
        }

        self.current = next;
        self.enter_pending = true;
        self.engine.actions.clear();
        // Drop one-shot input flags so a key still held from the previous
        // scene does not register as just-pressed in the new scene's first
        // updateActions in this same frame.
        self.engine.input.clearTransients();
        try self.ensureCurrentEntered();
    }

    // -- Renderer interface (called by ash.Session via duck typing) -----------

    pub fn createOnce(self: *SceneManager, session: *ash.Session) !void {
        const reg = self.current orelse return;
        try self.ensureRendererOnce(reg, session);
    }

    pub fn createSized(self: *SceneManager, session: *ash.Session, extent: ash.vk.Extent2D) !void {
        const reg = self.current orelse return;
        // While starting, a failure makes the session destroy the device
        // without calling destroyOnce.
        errdefer if (!session.running) self.destroyRenderer(reg);
        try self.ensureRendererSized(reg, session, extent);
    }

    pub fn destroySized(self: *SceneManager) void {
        if (self.current) |reg| self.destroyRendererSized(reg);
    }

    /// The device is going away, which does not have to be the end: Android
    /// takes the surface from an application in the background. The current
    /// scene therefore stays, and createOnce rebuilds its renderer.
    pub fn destroyOnce(self: *SceneManager) void {
        var it = self.scenes.iterator();
        while (it.next()) |entry| self.destroyRenderer(entry.value_ptr.*);
    }

    pub fn draw(self: *SceneManager, session: *ash.Session, frame: *const ash.Frame) !void {
        const reg = self.current orelse return error.NoActiveScene;

        self.engine.tick();

        try self.ensureCurrentEntered();
        try self.updateActions();

        var steps: u32 = 0;
        while (steps < max_sub_steps and self.engine.advanceFixedStep()) {
            if (reg.scene.update(self.engine)) {
                try self.transitionFromCurrent(session);
                if (self.current == null) return error.NoActiveScene;
                try self.ensureCurrentEntered();
                self.engine.discardAccumulator();
                try self.updateActions();
                break;
            }
            self.engine.actions.clearTransients();
            steps += 1;
        }
        if (steps == max_sub_steps) self.engine.discardAccumulator();

        self.engine.computeInterpAlpha();

        self.current.?.scene.preRender(self.engine);
        try self.current.?.renderer.draw(session, frame);
    }
};

// -- tests --------------------------------------------------------------------

/// Scene and renderer counting the calls.
const FakeScene = struct {
    loads: u32 = 0,
    exits: u32 = 0,
    unloads: u32 = 0,
    once: u32 = 0,
    sized: u32 = 0,
    fail_sized: bool = false,

    fn cast(ptr: *anyopaque) *FakeScene {
        return @ptrCast(@alignCast(ptr));
    }
    fn scene(self: *FakeScene) Scene {
        return .{ .ptr = self, .vtable = &.{
            .load = load,
            .enter = enter,
            .update = update,
            .exit = exit,
            .unload = unload,
            .actions = actions,
            .renderer = renderer,
        } };
    }
    fn load(ptr: *anyopaque, _: *Engine) anyerror!void {
        cast(ptr).loads += 1;
    }
    fn enter(_: *anyopaque, _: *Engine) anyerror!void {}
    fn update(_: *anyopaque, _: *Engine) bool {
        return false;
    }
    fn exit(ptr: *anyopaque, _: *Engine) void {
        cast(ptr).exits += 1;
    }
    fn unload(ptr: *anyopaque, _: *Engine) void {
        cast(ptr).unloads += 1;
    }
    fn actions(_: *anyopaque) ActionMap {
        return .{ .digital = &.{} };
    }
    fn renderer(ptr: *anyopaque) Renderer {
        return .{ .ptr = ptr, .vtable = &.{
            .createOnce = createOnce,
            .createSized = createSized,
            .destroySized = destroySized,
            .destroyOnce = destroyOnce,
            .draw = draw,
        } };
    }
    fn createOnce(ptr: *anyopaque, _: *ash.Session) anyerror!void {
        cast(ptr).once += 1;
    }
    fn createSized(ptr: *anyopaque, _: *ash.Session, _: ash.vk.Extent2D) anyerror!void {
        if (cast(ptr).fail_sized) return error.TestFailure;
        cast(ptr).sized += 1;
    }
    fn destroySized(ptr: *anyopaque) void {
        cast(ptr).sized -= 1;
    }
    fn destroyOnce(ptr: *anyopaque) void {
        cast(ptr).once -= 1;
    }
    fn draw(_: *anyopaque, _: *ash.Session, _: *const ash.Frame) anyerror!void {}
};

test "the current scene survives a lost surface" {
    if (ash.is_android) return error.SkipZigTest;
    const engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const manager = &engine.scene_manager;
    const extent: ash.vk.Extent2D = .{ .width = 1, .height = 1 };

    var fake: FakeScene = .{};
    try manager.register("fake", fake.scene());
    try manager.prepareStart("fake");
    try manager.createOnce(&engine.session);
    try manager.createSized(&engine.session, extent);

    manager.destroySized();
    manager.destroyOnce();
    try std.testing.expectEqual(0, fake.once);
    try std.testing.expectEqual(0, fake.exits);

    try manager.createOnce(&engine.session);
    try manager.createSized(&engine.session, extent);
    try std.testing.expect(manager.current != null);
    try std.testing.expectEqual(1, fake.once);
    try std.testing.expectEqual(1, fake.sized);

    manager.releaseScenes();
    try std.testing.expectEqual(FakeScene{ .loads = 1, .exits = 1, .unloads = 1 }, fake);
}

test "a failed start leaves no renderer behind" {
    if (ash.is_android) return error.SkipZigTest;
    const engine = try Engine.init(std.testing.allocator, .{});
    defer engine.deinit();
    const manager = &engine.scene_manager;

    var fake: FakeScene = .{ .fail_sized = true };
    try manager.register("fake", fake.scene());
    try manager.prepareStart("fake");
    defer manager.releaseScenes();
    try manager.createOnce(&engine.session);
    try std.testing.expectError(error.TestFailure, manager.createSized(&engine.session, .{ .width = 1, .height = 1 }));
    try std.testing.expectEqual(0, fake.once);
}

test "scenes are not used after a failed run" {
    if (ash.is_android) return error.SkipZigTest;
    const engine = try Engine.init(std.testing.allocator, .{});

    // A host which fails to start, like SDL without a Vulkan driver.
    var vtable = engine.session.host.vtable.*;
    vtable.start = struct {
        fn start(_: *anyopaque) anyerror!void {
            return error.TestFailure;
        }
    }.start;
    engine.session.host.vtable = &vtable;

    var fake: FakeScene = .{};
    try engine.scene_manager.register("fake", fake.scene());
    try std.testing.expectError(error.TestFailure, engine.scene_manager.run("fake"));
    const released: FakeScene = .{ .loads = 1, .exits = 1, .unloads = 1 };
    try std.testing.expectEqual(released, fake);

    engine.deinit();
    try std.testing.expectEqual(released, fake);
}
