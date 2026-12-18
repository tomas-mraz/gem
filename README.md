# gem

Zig port of the Go game engine at <https://github.com/tomas-mraz/gem>. Built on
Vulkan via [vulkan-ash](https://github.com/tomas-mraz/vulkan-ash); window and
input come from SDL3 (through `ash.DesktopHost` / `ash.sdl`).

The standard game loop is intentionally sequential:
Inputs → Update data → Draw → Present → repeat.

Entity-Component-System data is stored in archetypes (parallel arrays per
component combination). Systems are pure logic operating on those archetypes.

## Layout

```
gem/
├── build.zig
├── build.zig.zon
└── src/
    ├── root.zig             — module surface (re-exports)
    ├── engine.zig           — Engine + Config; fixed-step game loop
    ├── scene.zig            — Scene and Renderer vtables
    ├── scene_manager.zig    — Scene registry, event routing, ash.Session driver
    ├── actions.zig          — ActionSet, ActionMap, digital + axis bindings
    ├── input.zig            — Input state (keys, mouse, scroll)
    ├── sdl_input.zig        — SDL polling bridge into Input
    ├── component.zig        — Position, Velocity, Color, Angle, EntityID, …
    ├── archetype.zig        — Archetype with parallel component slices
    ├── resource_manager.zig — File/JSON resource cache
    └── text/                — gem.text: font layout + MSDF text rendering
        ├── root.zig         — module surface, default_font
        ├── ttf.zig          — TrueType reader (cmap, metrics, glyf, GPOS/kern kerning)
        ├── shape.zig        — outline edges, distances, edge coloring
        ├── msdf.zig         — MTSDF generator (RGB = MSDF, A = true SDF)
        ├── atlas.zig        — FontAtlas: per-glyph MSDF, packing, metrics, kerning
        ├── layout.zig       — UTF-8 → GlyphInstance (kerning, wrapping, alignment)
        ├── renderer.zig     — TextRenderer: atlas texture, pipeline, instanced draws
        ├── shaders/         — GLSL sources + precompiled SPIR-V
        └── fonts/           — DejaVu Sans (default_font) + license
```

## Build

```bash
export VULKAN_SDK=/usr   # or the path containing share/vulkan/registry/vk.xml
zig build                # libgem.a
zig build test           # run unit tests
zig build shaders        # recompile src/text/shaders/*.spv (needs glslangValidator)
```

The text shaders are committed as SPIR-V, so packages that use gem need no
GLSL compiler. After editing `src/text/shaders/*.vert|frag` run
`zig build shaders` and commit the `.spv` files.

## API surface (selected)

| Symbol                     | Description                                       |
|----------------------------|---------------------------------------------------|
| `gem.Engine.init(...)`     | Create engine, SDL host and Vulkan session        |
| `engine.run(scene)`        | Register one scene and run it                     |
| `engine.scene_manager`     | Register multiple scenes + event-bound transitions|
| `engine.deltaTime()`       | Fixed simulation step (seconds)                   |
| `engine.frameTime()`       | Last render-frame duration (seconds)              |
| `engine.interpolationAlpha()` | [0..1] for renderer-side state interpolation   |
| `gem.text.FontAtlas.build(...)` | MSDF atlas + metrics + kerning from a TTF     |
| `gem.text.appendText(...)` | Lay out UTF-8 text into `GlyphInstance`s         |
| `gem.text.measureText(...)`| Size of laid out text                             |
| `gem.text.TextRenderer`    | Draws glyph instances inside your render pass     |
| `gem.text.default_font`    | Embedded DejaVu Sans                              |

## Text

```zig
const text = gem.text;

// Scene.load — CPU only, ~80 ms in ReleaseFast for ~340 glyphs (all cores)
atlas = try text.FontAtlas.build(allocator, text.default_font, .{});

// Renderer.createOnce / createSized / destroySized / destroyOnce
try text_renderer.createOnce(session, &atlas);
try text_renderer.createSized(render_pass, swapchain.surface_format.format, swapchain.swap_images.len);
text_renderer.destroySized();
text_renderer.destroyOnce();

// Renderer.draw — lay out, then record inside your render pass
instances.clearRetainingCapacity();
_ = try text.appendText(allocator, &instances, &atlas, "Příliš žluťoučký kůň", .{ 20, 20 }, .{
    .size = 24, .color = .{ 255, 255, 255, 255 }, .max_width = 400, .alignment = .center,
});
try text_renderer.record(frame, &.{.{
    .instances = instances.items,
    .transform = text.screenTransform(w, h), // pixels, y down; 3D: proj * view * model
    .outline = .{ .width = 0.05, .color = .{ 0, 0, 0, 255 } },
}});
```

- Layout space has y down; origin is the top-left of the text block.
- The default charset covers ASCII, Latin-1, Latin Extended-A (Czech etc.),
  typographic punctuation and arrows; pass `.charset` for more.
- The text pipeline has no depth test; draw it after the 3D scene.
- Limits: TrueType outlines only (no CFF `.otf`), no GSUB shaping
  (ligatures, complex scripts) and no bidi.
- Example: `gem-examples/text`.

## Notes vs. the Go original

- Resource manager is single-threaded (Go used an `RwLock`); the engine never
  touches resources from background goroutines, so the lock added cost without
  buying anything in practice.
- Entity IDs are an atomic-counter `u64` instead of UUIDs.
- Input is polled from SDL's keyboard/mouse state once per fixed update;
  gem-go used GLFW callbacks, but ash.DesktopHost owns the SDL event queue.
