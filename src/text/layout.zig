//! Text layout: UTF-8 -> positioned glyph quads (GPU instance data).
//!
//! Layout space has x to the right and y down, in arbitrary units (pixels
//! for screen text, world units for 3D text). `origin` is the top-left
//! corner of the text block; the first baseline sits `ascender * size` below
//! it. Handles kerning, letter spacing, explicit newlines, word wrapping at
//! spaces and left/center/right alignment.

const std = @import("std");
const atlas_mod = @import("atlas.zig");

const Allocator = std.mem.Allocator;
const FontAtlas = atlas_mod.FontAtlas;

/// One glyph quad: the per-instance vertex data of the text pipeline.
pub const GlyphInstance = extern struct {
    /// x0, y0, x1, y1 in layout space (y0 = top).
    rect: [4]f32,
    /// u0, v0, u1, v1 (v0 = top).
    uv: [4]f32,
    /// RGBA8, sRGB-encoded like any color picker value.
    color: [4]u8,
};

pub const Align = enum { left, center, right };

pub const Style = struct {
    /// Em size in layout units (font size).
    size: f32 = 32,
    color: [4]u8 = .{ 255, 255, 255, 255 },
    alignment: Align = .left,
    /// Wrap lines at spaces to fit this width.
    max_width: ?f32 = null,
    /// Multiplier of the font's line height.
    line_spacing: f32 = 1.0,
    /// Extra space after every glyph, in layout units.
    letter_spacing: f32 = 0,
    kerning: bool = true,
};

pub const Bounds = struct {
    width: f32 = 0,
    height: f32 = 0,
    lines: u32 = 0,
};

/// Lays `text` out and appends one instance per visible glyph to `out`.
pub fn append(
    allocator: Allocator,
    out: *std.ArrayList(GlyphInstance),
    atlas: *const FontAtlas,
    text: []const u8,
    origin: [2]f32,
    style: Style,
) !Bounds {
    return run(atlas, text, origin, style, .{ .allocator = allocator, .out = out });
}

/// Size of the laid out text without producing instances.
pub fn measure(atlas: *const FontAtlas, text: []const u8, style: Style) Bounds {
    return run(atlas, text, .{ 0, 0 }, style, null) catch unreachable;
}

const Sink = struct {
    allocator: Allocator,
    out: *std.ArrayList(GlyphInstance),
};

fn run(atlas: *const FontAtlas, text: []const u8, origin: [2]f32, style: Style, sink: ?Sink) !Bounds {
    const line_height = atlas.metrics.line_height * style.size * style.line_spacing;
    var bounds: Bounds = .{};

    // Pass 1 finds the lines and their widths (needed for alignment),
    // pass 2 emits glyphs.
    const block_width = style.max_width orelse blk: {
        var widest: f32 = 0;
        var lines = LineIterator{ .atlas = atlas, .text = text, .style = style };
        while (lines.next()) |line| widest = @max(widest, line.width);
        break :blk widest;
    };

    var lines = LineIterator{ .atlas = atlas, .text = text, .style = style };
    var baseline = origin[1] + atlas.metrics.ascender * style.size;
    while (lines.next()) |line| {
        bounds.lines += 1;
        bounds.width = @max(bounds.width, line.width);

        if (sink) |s| {
            const offset: f32 = switch (style.alignment) {
                .left => 0,
                .center => (block_width - line.width) * 0.5,
                .right => block_width - line.width,
            };
            var pen = Pen{ .atlas = atlas, .style = style, .x = origin[0] + offset };
            var it = Utf8Iterator{ .bytes = text[line.start..line.end] };
            while (it.next()) |cp| {
                const g, const x = pen.advance(cp);
                if (!g.visible) continue;
                try s.out.append(s.allocator, .{
                    .rect = .{
                        x + g.plane.left * style.size,
                        baseline - g.plane.top * style.size,
                        x + g.plane.right * style.size,
                        baseline - g.plane.bottom * style.size,
                    },
                    .uv = .{ g.uv.left, g.uv.top, g.uv.right, g.uv.bottom },
                    .color = style.color,
                });
            }
        }
        baseline += line_height;
    }

    if (bounds.lines > 0) {
        bounds.height = (atlas.metrics.ascender - atlas.metrics.descender) * style.size +
            @as(f32, @floatFromInt(bounds.lines - 1)) * line_height;
    }
    return bounds;
}

/// Pen moving along one line: applies kerning and letter spacing.
const Pen = struct {
    atlas: *const FontAtlas,
    style: Style,
    x: f32 = 0,
    prev: ?u21 = null,

    /// Returns the glyph and the pen position to draw it at, then moves on.
    fn advance(self: *Pen, cp: u21) struct { *const atlas_mod.Glyph, f32 } {
        if (self.style.kerning) {
            if (self.prev) |p| self.x += self.atlas.kern(p, cp) * self.style.size;
        }
        const g = self.atlas.glyph(cp);
        const at = self.x;
        self.x += g.advance * self.style.size + self.style.letter_spacing;
        self.prev = cp;
        return .{ g, at };
    }
};

const Line = struct {
    start: usize,
    end: usize,
    width: f32,
};

/// Splits text into lines at '\n' and, with max_width, at spaces.
const LineIterator = struct {
    atlas: *const FontAtlas,
    text: []const u8,
    style: Style,
    pos: usize = 0,
    done: bool = false,

    fn next(self: *LineIterator) ?Line {
        if (self.done) return null;
        const start = self.pos;
        var pen = Pen{ .atlas = self.atlas, .style = self.style };
        // Last place where the line may break: end of the word before a
        // space, and where the next line would start.
        var break_end: ?usize = null;
        var break_width: f32 = 0;
        var break_next: usize = 0;

        var it = Utf8Iterator{ .bytes = self.text, .pos = start };
        while (true) {
            const cp_start = it.pos;
            const cp = it.next() orelse {
                self.done = true;
                return .{ .start = start, .end = self.text.len, .width = trimmedWidth(pen) };
            };
            if (cp == '\n') {
                self.pos = it.pos;
                return .{ .start = start, .end = cp_start, .width = trimmedWidth(pen) };
            }
            if (cp == ' ') {
                break_end = cp_start;
                break_width = pen.x;
                break_next = it.pos;
            }
            const width_before = pen.x;
            _ = pen.advance(cp);
            if (self.style.max_width) |max| {
                const g = self.atlas.glyph(cp);
                const ink_right = width_before + g.advance * self.style.size;
                if (cp != ' ' and ink_right > max and cp_start > start) {
                    if (break_end) |end| {
                        // Wrap at the last space, skipping the spaces.
                        var next_start = break_next;
                        while (next_start < self.text.len and self.text[next_start] == ' ') next_start += 1;
                        self.pos = next_start;
                        return .{ .start = start, .end = end, .width = break_width };
                    }
                    // A single word wider than the line: break inside it.
                    self.pos = cp_start;
                    return .{ .start = start, .end = cp_start, .width = width_before };
                }
            }
        }
    }

    fn trimmedWidth(pen: Pen) f32 {
        // Drop the trailing letter spacing.
        if (pen.prev == null) return 0;
        return pen.x - pen.style.letter_spacing;
    }
};

/// Lenient UTF-8 decoder: invalid sequences become U+FFFD.
pub const Utf8Iterator = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn next(self: *Utf8Iterator) ?u21 {
        if (self.pos >= self.bytes.len) return null;
        const first = self.bytes[self.pos];
        const len = std.unicode.utf8ByteSequenceLength(first) catch {
            self.pos += 1;
            return 0xFFFD;
        };
        if (self.pos + len > self.bytes.len) {
            self.pos += 1;
            return 0xFFFD;
        }
        const cp = std.unicode.utf8Decode(self.bytes[self.pos..][0..len]) catch {
            self.pos += 1;
            return 0xFFFD;
        };
        self.pos += len;
        return cp;
    }
};

test "utf8 iterator" {
    var it = Utf8Iterator{ .bytes = "ač\xFFx" };
    try std.testing.expectEqual(@as(?u21, 'a'), it.next());
    try std.testing.expectEqual(@as(?u21, 'č'), it.next());
    try std.testing.expectEqual(@as(?u21, 0xFFFD), it.next());
    try std.testing.expectEqual(@as(?u21, 'x'), it.next());
    try std.testing.expectEqual(@as(?u21, null), it.next());
}
