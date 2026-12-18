//! MSDF font atlas: generates an MTSDF bitmap per glyph, packs them into one
//! RGBA8 texture and keeps the metrics layout needs (advances, plane bounds,
//! UV rectangles, kerning). Built once on the CPU; the result does not refer
//! to the font data any more.

const std = @import("std");
const ttf = @import("ttf.zig");
const shape_mod = @import("shape.zig");
const msdf = @import("msdf.zig");

const Allocator = std.mem.Allocator;

/// Rectangle; for plane bounds in em units relative to the pen position
/// (y up), for UVs in normalized texture coordinates (v down).
pub const Rect = struct {
    left: f32 = 0,
    bottom: f32 = 0,
    right: f32 = 0,
    top: f32 = 0,
};

pub const Glyph = struct {
    /// Horizontal advance in em.
    advance: f32,
    /// Quad around the glyph in em, relative to the pen on the baseline.
    plane: Rect = .{},
    /// Texture coordinates of the quad: left/right = u, top/bottom = v.
    uv: Rect = .{},
    /// False for whitespace: nothing to draw.
    visible: bool = false,
};

pub const CodepointRange = struct {
    first: u21,
    last: u21,
};

/// Printable ASCII, Latin-1 Supplement and Latin Extended-A (covers Czech
/// and most European languages), plus typographic punctuation.
pub const default_charset = [_]CodepointRange{
    .{ .first = 0x20, .last = 0x7E },
    .{ .first = 0xA0, .last = 0xFF },
    .{ .first = 0x100, .last = 0x17F },
    .{ .first = 0x2013, .last = 0x2014 }, // – —
    .{ .first = 0x2018, .last = 0x201E }, // ‘ ’ ‚ “ ” „
    .{ .first = 0x2022, .last = 0x2022 }, // •
    .{ .first = 0x2026, .last = 0x2026 }, // …
    .{ .first = 0x20AC, .last = 0x20AC }, // €
    .{ .first = 0x2190, .last = 0x2193 }, // ← ↑ → ↓
    .{ .first = 0xFFFD, .last = 0xFFFD }, // replacement character
};

pub const Options = struct {
    /// Atlas pixels per em. 32–64 is plenty for MSDF.
    em_size: f32 = 48,
    /// Width of the distance range in atlas pixels. Bigger allows thicker
    /// outlines/glow and stronger minification, at the cost of atlas space.
    px_range: f32 = 8,
    /// Empty pixels between packed glyphs.
    spacing: u32 = 2,
    charset: []const CodepointRange = &default_charset,
    /// Corner angle threshold for edge coloring (radians).
    corner_angle: f64 = 3.0,
    max_size: u32 = 4096,
    /// Worker threads for MSDF generation; null = one per CPU core.
    threads: ?usize = null,
};

pub const Metrics = struct {
    /// Distance from the baseline to the top of the line, in em (positive).
    ascender: f32,
    /// Distance from the baseline to the bottom of the line, in em (negative).
    descender: f32,
    /// Baseline-to-baseline distance in em.
    line_height: f32,
};

pub const FontAtlas = struct {
    allocator: Allocator,

    width: u32,
    height: u32,
    /// RGBA8, rows top-down; upload as an UNORM (not sRGB) texture.
    pixels: []u8,

    em_size: f32,
    px_range: f32,
    metrics: Metrics,

    glyphs: std.AutoHashMapUnmanaged(u21, Glyph) = .empty,
    /// Glyph drawn for code points the atlas does not have.
    fallback: Glyph,
    /// Kerning in em, keyed by (left << 32) | right code point.
    kerning: std.AutoHashMapUnmanaged(u64, f32) = .empty,

    pub fn deinit(self: *FontAtlas) void {
        self.allocator.free(self.pixels);
        self.glyphs.deinit(self.allocator);
        self.kerning.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn glyph(self: *const FontAtlas, codepoint: u21) *const Glyph {
        if (self.glyphs.getPtr(codepoint)) |g| return g;
        return &self.fallback;
    }

    pub fn kern(self: *const FontAtlas, left: u21, right: u21) f32 {
        return self.kerning.get(kernKey(left, right)) orelse 0;
    }

    /// Generates the atlas from TrueType font data.
    pub fn build(allocator: Allocator, font_data: []const u8, options: Options) !FontAtlas {
        const font = try ttf.Font.init(font_data);
        const units: f64 = @floatFromInt(font.units_per_em);
        const em_scale: f64 = @as(f64, options.em_size) / units; // px per font unit

        // -- collect code points and their glyphs ----------------------------
        var entries: std.ArrayList(Entry) = .empty;
        defer {
            for (entries.items) |*e| {
                allocator.free(e.bitmap);
                e.shape.deinit(allocator);
            }
            entries.deinit(allocator);
        }
        // One bitmap per glyph id; several code points may share a glyph.
        var by_glyph: std.AutoHashMapUnmanaged(ttf.GlyphId, usize) = .empty;
        defer by_glyph.deinit(allocator);
        var codepoints: std.ArrayList(struct { cp: u21, glyph: ttf.GlyphId }) = .empty;
        defer codepoints.deinit(allocator);

        // .notdef first: it becomes the fallback.
        try addGlyphEntry(allocator, &font, 0, em_scale, options, &entries, &by_glyph);
        for (options.charset) |range| {
            var cp = range.first;
            while (cp <= range.last) : (cp += 1) {
                const g = font.glyphIndex(cp);
                if (g == 0) continue;
                try addGlyphEntry(allocator, &font, g, em_scale, options, &entries, &by_glyph);
                try codepoints.append(allocator, .{ .cp = cp, .glyph = g });
            }
        }

        // -- distance fields (parallel) ---------------------------------------
        try generateAll(entries.items, em_scale, options);

        // -- pack -------------------------------------------------------------
        const order = try allocator.alloc(usize, entries.items.len);
        defer allocator.free(order);
        for (order, 0..) |*o, i| o.* = i;
        std.mem.sort(usize, order, entries.items, struct {
            fn lessThan(items: []const Entry, a: usize, b: usize) bool {
                if (items[a].h != items[b].h) return items[a].h > items[b].h;
                return items[a].w > items[b].w;
            }
        }.lessThan);

        var size: u32 = 128;
        while (!pack(entries.items, order, size, options.spacing)) {
            size *= 2;
            if (size > options.max_size) return error.AtlasTooSmall;
        }
        var atlas_h = size;
        // Trim unused rows down to a power of two.
        var used_h: u32 = 0;
        for (entries.items) |e| used_h = @max(used_h, e.y + e.h + options.spacing);
        while (atlas_h / 2 >= used_h and atlas_h > 64) atlas_h /= 2;

        // -- blit -------------------------------------------------------------
        const pixels = try allocator.alloc(u8, @as(usize, size) * atlas_h * 4);
        errdefer allocator.free(pixels);
        @memset(pixels, 0);
        for (entries.items) |e| {
            if (e.w == 0) continue;
            for (0..e.h) |row| {
                // Bitmap rows are bottom-up, the texture is top-down.
                const dst_row = e.y + (e.h - 1 - row);
                for (0..e.w) |col| {
                    const src = e.bitmap[(row * e.w + col) * 4 ..][0..4];
                    const dst = pixels[((dst_row * size) + e.x + col) * 4 ..][0..4];
                    for (0..4) |ch| dst[ch] = toByte(src[ch]);
                }
            }
        }

        // -- glyph table ------------------------------------------------------
        var self: FontAtlas = .{
            .allocator = allocator,
            .width = size,
            .height = atlas_h,
            .pixels = pixels,
            .em_size = options.em_size,
            .px_range = options.px_range,
            .metrics = .{
                .ascender = @floatCast(@as(f64, @floatFromInt(font.ascender)) / units),
                .descender = @floatCast(@as(f64, @floatFromInt(font.descender)) / units),
                .line_height = @floatCast(@as(f64, @floatFromInt(@as(i32, font.ascender) - font.descender + font.line_gap)) / units),
            },
            .fallback = undefined,
        };
        errdefer {
            self.glyphs.deinit(allocator);
            self.kerning.deinit(allocator);
        }

        self.fallback = entries.items[0].toGlyph(options.em_size, size, atlas_h);
        for (codepoints.items) |c| {
            const e = &entries.items[by_glyph.get(c.glyph).?];
            try self.glyphs.put(allocator, c.cp, e.toGlyph(options.em_size, size, atlas_h));
        }

        // -- kerning between all pairs of the charset --------------------------
        for (codepoints.items) |left| {
            for (codepoints.items) |right| {
                const k = font.kerning(left.glyph, right.glyph);
                if (k == 0) continue;
                const value: f32 = @floatCast(@as(f64, @floatFromInt(k)) / units);
                try self.kerning.put(allocator, kernKey(left.cp, right.cp), value);
            }
        }

        return self;
    }
};

fn kernKey(left: u21, right: u21) u64 {
    return (@as(u64, left) << 32) | right;
}

fn toByte(v: f32) u8 {
    const c = std.math.clamp(v, 0, 1);
    return @intFromFloat(@round(c * 255));
}

const Entry = struct {
    glyph: ttf.GlyphId,
    advance: f32, // em
    // bitmap size and placement in the atlas (px)
    w: u32 = 0,
    h: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    // pen origin inside the bitmap (px from left / bottom)
    origin_x: f64 = 0,
    origin_y: f64 = 0,
    shape: shape_mod.Shape = .{},
    bitmap: []f32 = &.{},
    failed: bool = false,

    fn toGlyph(self: *const Entry, em_size: f32, atlas_w: u32, atlas_h: u32) Glyph {
        if (self.w == 0) return .{ .advance = self.advance };
        const em: f64 = em_size;
        const aw: f32 = @floatFromInt(atlas_w);
        const ah: f32 = @floatFromInt(atlas_h);
        return .{
            .advance = self.advance,
            .visible = true,
            .plane = .{
                .left = @floatCast(-self.origin_x / em),
                .bottom = @floatCast(-self.origin_y / em),
                .right = @floatCast((@as(f64, @floatFromInt(self.w)) - self.origin_x) / em),
                .top = @floatCast((@as(f64, @floatFromInt(self.h)) - self.origin_y) / em),
            },
            .uv = .{
                .left = @as(f32, @floatFromInt(self.x)) / aw,
                .right = @as(f32, @floatFromInt(self.x + self.w)) / aw,
                .top = @as(f32, @floatFromInt(self.y)) / ah,
                .bottom = @as(f32, @floatFromInt(self.y + self.h)) / ah,
            },
        };
    }
};

/// Loads the outline and sizes the bitmap; the distance field itself is
/// generated later by generateAll.
fn addGlyphEntry(
    allocator: Allocator,
    font: *const ttf.Font,
    glyph: ttf.GlyphId,
    em_scale: f64,
    options: Options,
    entries: *std.ArrayList(Entry),
    by_glyph: *std.AutoHashMapUnmanaged(ttf.GlyphId, usize),
) !void {
    const gop = try by_glyph.getOrPut(allocator, glyph);
    if (gop.found_existing) return;
    gop.value_ptr.* = entries.items.len;

    const units: f64 = @floatFromInt(font.units_per_em);
    var entry: Entry = .{
        .glyph = glyph,
        .advance = @floatCast(@as(f64, @floatFromInt(font.hMetrics(glyph).advance)) / units),
    };
    errdefer entry.shape.deinit(allocator);
    try font.glyphShape(allocator, glyph, &entry.shape);

    if (!entry.shape.isEmpty()) {
        try entry.shape.colorEdges(allocator, options.corner_angle, 0);
        const b = entry.shape.bounds();
        const pad: f64 = @as(f64, options.px_range) * 0.5 + 1.0;
        const x0 = @floor(b.min.x * em_scale - pad);
        const y0 = @floor(b.min.y * em_scale - pad);
        const x1 = @ceil(b.max.x * em_scale + pad);
        const y1 = @ceil(b.max.y * em_scale + pad);
        entry.w = @intFromFloat(x1 - x0);
        entry.h = @intFromFloat(y1 - y0);
        entry.origin_x = -x0;
        entry.origin_y = -y0;
        entry.bitmap = try allocator.alloc(f32, @as(usize, entry.w) * entry.h * 4);
    }
    errdefer allocator.free(entry.bitmap);
    try entries.append(allocator, entry);
}

const Work = struct {
    entries: []Entry,
    next: std.atomic.Value(usize) = .init(0),
    em_scale: f64,
    px_range: f64,

    fn run(self: *Work) void {
        // Scratch memory of the generator; thread-safe.
        const scratch = std.heap.smp_allocator;
        while (true) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.entries.len) return;
            const e = &self.entries[i];
            if (e.w == 0) continue;
            msdf.generate(scratch, &e.shape, e.bitmap, e.w, e.h, self.px_range / self.em_scale, .{
                .scale = self.em_scale,
                .translate = .{ .x = e.origin_x / self.em_scale, .y = e.origin_y / self.em_scale },
            }) catch {
                e.failed = true;
            };
        }
    }
};

fn generateAll(entries: []Entry, em_scale: f64, options: Options) !void {
    var work: Work = .{ .entries = entries, .em_scale = em_scale, .px_range = options.px_range };
    const cpus = options.threads orelse (std.Thread.getCpuCount() catch 1);
    const count = std.math.clamp(cpus, 1, 32);

    var threads: [32]std.Thread = undefined;
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    while (spawned + 1 < count) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, Work.run, .{&work}) catch break;
    }
    work.run(); // this thread helps too
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;

    for (entries) |e| if (e.failed) return error.OutOfMemory;
}

/// Shelf packing in the order given; false when it does not fit.
fn pack(entries: []Entry, order: []const usize, size: u32, spacing: u32) bool {
    var x: u32 = spacing;
    var y: u32 = spacing;
    var shelf_h: u32 = 0;
    for (order) |i| {
        const e = &entries[i];
        if (e.w == 0) continue;
        if (e.w + 2 * spacing > size) return false;
        if (x + e.w + spacing > size) {
            x = spacing;
            y += shelf_h + spacing;
            shelf_h = 0;
        }
        if (y + e.h + spacing > size) return false;
        e.x = x;
        e.y = y;
        x += e.w + spacing;
        shelf_h = @max(shelf_h, e.h);
    }
    return true;
}
