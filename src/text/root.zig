//! gem.text — font layout and MSDF text rendering.
//!
//!   font bytes ──ttf──▶ outlines ──msdf──▶ FontAtlas (RGBA8 MTSDF + metrics)
//!   UTF-8 text ──layout──▶ []GlyphInstance (GPU instance data)
//!   TextRenderer: atlas texture + pipeline, one instanced draw per batch
//!
//! The CPU part (ttf, shape, msdf, atlas, layout) has no Vulkan dependency;
//! only renderer.zig uses ash.
//!
//! Typical use from a gem scene:
//!
//!     var atlas = try gem.text.FontAtlas.build(allocator, gem.text.default_font, .{});
//!     // Renderer.createOnce:  try text_renderer.createOnce(session, &atlas);
//!     // Renderer.createSized: try text_renderer.createSized(render_pass, format, image_count);
//!     // every frame:          _ = try gem.text.appendText(allocator, &instances, &atlas, "Hi", .{ 10, 10 }, .{});
//!     // in the render pass:   try text_renderer.record(frame, &.{.{ .instances = instances.items,
//!     //                           .transform = gem.text.screenTransform(w, h) }});

const std = @import("std");

pub const ttf = @import("ttf.zig");
pub const shape = @import("shape.zig");
pub const msdf = @import("msdf.zig");
pub const atlas = @import("atlas.zig");
pub const layout = @import("layout.zig");
pub const renderer = @import("renderer.zig");

pub const Font = ttf.Font;
pub const FontAtlas = atlas.FontAtlas;
pub const AtlasOptions = atlas.Options;
pub const CodepointRange = atlas.CodepointRange;
pub const Glyph = atlas.Glyph;

pub const GlyphInstance = layout.GlyphInstance;
pub const Style = layout.Style;
pub const Align = layout.Align;
pub const Bounds = layout.Bounds;
pub const appendText = layout.append;
pub const measureText = layout.measure;

pub const TextRenderer = renderer.TextRenderer;
pub const Mat4 = renderer.Mat4;
pub const Draw = renderer.Draw;
pub const Outline = renderer.Outline;
pub const screenTransform = renderer.screenTransform;

/// DejaVu Sans (Bitstream Vera license, see fonts/LICENSE-DejaVu.txt).
/// Only embedded into binaries that reference it.
pub const default_font: []const u8 = @embedFile("fonts/DejaVuSans.ttf");

test {
    std.testing.refAllDecls(@This());
    _ = shape;
    _ = msdf;
    _ = layout;
}

const test_font = default_font;

test "ttf: cmap, metrics, kerning" {
    const font = try Font.init(test_font);
    try std.testing.expectEqual(@as(u16, 2048), font.units_per_em);
    const a = font.glyphIndex('A');
    const v = font.glyphIndex('V');
    try std.testing.expect(a != 0 and v != 0);
    try std.testing.expect(font.glyphIndex('č') != 0);
    try std.testing.expect(font.hMetrics(a).advance > 0);
    // "AV" is a classic negative kerning pair.
    try std.testing.expect(font.kerning(a, v) < 0);
}

test "ttf: composite glyph has an outline" {
    const allocator = std.testing.allocator;
    const font = try Font.init(test_font);
    var s: shape.Shape = .{};
    defer s.deinit(allocator);
    try font.glyphShape(allocator, font.glyphIndex('č'), &s);
    // 'c' plus the caron
    try std.testing.expect(s.contours.items.len >= 2);
}

test "atlas + layout" {
    const allocator = std.testing.allocator;
    const charset = [_]CodepointRange{.{ .first = 0x20, .last = 0x7E }};
    var fa = try FontAtlas.build(allocator, test_font, .{ .charset = &charset, .em_size = 24, .px_range = 4 });
    defer fa.deinit();

    try std.testing.expect(fa.glyph('A').visible);
    try std.testing.expect(!fa.glyph(' ').visible);
    try std.testing.expect(fa.kern('A', 'V') < 0);

    // Center of the 'o' ring is outside, the ring itself inside.
    var list: std.ArrayList(GlyphInstance) = .empty;
    defer list.deinit(allocator);
    const bounds = try appendText(allocator, &list, &fa, "Hello world", .{ 0, 0 }, .{ .size = 20 });
    try std.testing.expectEqual(@as(usize, 10), list.items.len); // space has no quad
    try std.testing.expectEqual(@as(u32, 1), bounds.lines);

    const wrapped = measureText(&fa, "Hello world", .{ .size = 20, .max_width = bounds.width * 0.7 });
    try std.testing.expectEqual(@as(u32, 2), wrapped.lines);

    // Kerning makes "AV" narrower than "A" + "V".
    const av = measureText(&fa, "AV", .{ .size = 100 }).width;
    const unkerned = measureText(&fa, "AV", .{ .size = 100, .kerning = false }).width;
    try std.testing.expect(av < unkerned);
}
