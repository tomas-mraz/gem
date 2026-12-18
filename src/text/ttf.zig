//! Minimal TrueType (glyf) font reader: what text layout and MSDF need.
//!
//! - cmap formats 4 and 12 (Unicode -> glyph index)
//! - head / hhea / hmtx / maxp (metrics)
//! - glyf + loca outlines, simple and composite glyphs (quadratic curves)
//! - kerning from GPOS PairPos (formats 1 and 2, also via Extension lookups),
//!   falling back to the legacy `kern` table (format 0)
//!
//! CFF outlines (.otf with PostScript curves) are not supported.
//! The font data is borrowed, not copied: it must outlive the Font.

const std = @import("std");
const shape_mod = @import("shape.zig");

const Allocator = std.mem.Allocator;
const Vec2 = shape_mod.Vec2;
const Shape = shape_mod.Shape;

pub const Error = error{
    InvalidFont,
    MissingTable,
    UnsupportedFont,
};

pub const GlyphId = u16;

pub const OutlineError = Error || Allocator.Error;

pub const HMetrics = struct {
    advance: u16,
    left_side_bearing: i16,
};

pub const BBox = struct {
    x_min: i16 = 0,
    y_min: i16 = 0,
    x_max: i16 = 0,
    y_max: i16 = 0,

    pub fn isEmpty(self: BBox) bool {
        return self.x_max <= self.x_min or self.y_max <= self.y_min;
    }
};

const Table = struct {
    offset: u32,
    length: u32,
};

pub const Font = struct {
    data: []const u8,

    units_per_em: u16,
    num_glyphs: u16,
    long_loca: bool,
    ascender: i16,
    descender: i16,
    line_gap: i16,
    num_h_metrics: u16,

    cmap_subtable: u32,
    cmap_format: u16,

    loca: Table,
    glyf: Table,
    hmtx: Table,
    kern: ?Table,
    gpos: ?Table,

    pub fn init(data: []const u8) Error!Font {
        if (data.len < 12) return error.InvalidFont;
        const version = try readU32(data, 0);
        switch (version) {
            0x00010000, 0x74727565 => {}, // TrueType / 'true'
            0x4F54544F => return error.UnsupportedFont, // 'OTTO' = CFF
            else => return error.InvalidFont,
        }

        const head = try findTable(data, "head") orelse return error.MissingTable;
        const hhea = try findTable(data, "hhea") orelse return error.MissingTable;
        const maxp = try findTable(data, "maxp") orelse return error.MissingTable;
        const cmap = try findTable(data, "cmap") orelse return error.MissingTable;

        var font: Font = .{
            .data = data,
            .units_per_em = try readU16(data, head.offset + 18),
            .num_glyphs = try readU16(data, maxp.offset + 4),
            .long_loca = (try readI16(data, head.offset + 50)) != 0,
            .ascender = try readI16(data, hhea.offset + 4),
            .descender = try readI16(data, hhea.offset + 6),
            .line_gap = try readI16(data, hhea.offset + 8),
            .num_h_metrics = try readU16(data, hhea.offset + 34),
            .cmap_subtable = 0,
            .cmap_format = 0,
            .loca = try findTable(data, "loca") orelse return error.MissingTable,
            .glyf = try findTable(data, "glyf") orelse return error.MissingTable,
            .hmtx = try findTable(data, "hmtx") orelse return error.MissingTable,
            .kern = try findTable(data, "kern"),
            .gpos = try findTable(data, "GPOS"),
        };
        if (font.units_per_em == 0 or font.num_h_metrics == 0) return error.InvalidFont;
        try font.selectCmap(cmap);
        return font;
    }

    fn selectCmap(self: *Font, cmap: Table) Error!void {
        const d = self.data;
        const count = try readU16(d, cmap.offset + 2);
        var best_score: u8 = 0;
        for (0..count) |i| {
            const rec = cmap.offset + 4 + @as(u32, @intCast(i)) * 8;
            const platform = try readU16(d, rec);
            const encoding = try readU16(d, rec + 2);
            const sub = cmap.offset + try readU32(d, rec + 4);
            const format = try readU16(d, sub);
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            if (!unicode) continue;
            const score: u8 = switch (format) {
                12 => 2,
                4 => 1,
                else => 0,
            };
            if (score > best_score) {
                best_score = score;
                self.cmap_subtable = sub;
                self.cmap_format = format;
            }
        }
        if (best_score == 0) return error.UnsupportedFont;
    }

    /// Glyph for a Unicode code point; 0 (.notdef) when the font lacks it.
    pub fn glyphIndex(self: *const Font, codepoint: u21) GlyphId {
        return switch (self.cmap_format) {
            4 => self.cmap4(codepoint) catch 0,
            12 => self.cmap12(codepoint) catch 0,
            else => 0,
        };
    }

    fn cmap4(self: *const Font, codepoint: u21) Error!GlyphId {
        if (codepoint > 0xFFFF) return 0;
        const c: u16 = @intCast(codepoint);
        const d = self.data;
        const sub = self.cmap_subtable;
        const seg_x2: u32 = try readU16(d, sub + 6);
        const end_codes = sub + 14;
        const start_codes = end_codes + seg_x2 + 2;
        const deltas = start_codes + seg_x2;
        const range_offsets = deltas + seg_x2;

        // Binary search over end codes.
        var lo: u32 = 0;
        var hi: u32 = seg_x2 / 2;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (try readU16(d, end_codes + mid * 2) < c) lo = mid + 1 else hi = mid;
        }
        if (lo >= seg_x2 / 2) return 0;
        const seg = lo * 2;
        const start = try readU16(d, start_codes + seg);
        if (c < start) return 0;
        const delta = try readU16(d, deltas + seg);
        const range_offset = try readU16(d, range_offsets + seg);
        if (range_offset == 0) return c +% delta;
        const addr = range_offsets + seg + range_offset + 2 * @as(u32, c - start);
        const g = try readU16(d, addr);
        return if (g == 0) 0 else g +% delta;
    }

    fn cmap12(self: *const Font, codepoint: u21) Error!GlyphId {
        const d = self.data;
        const sub = self.cmap_subtable;
        const groups = try readU32(d, sub + 12);
        var lo: u32 = 0;
        var hi: u32 = groups;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            const rec = sub + 16 + mid * 12;
            const start = try readU32(d, rec);
            const end = try readU32(d, rec + 4);
            if (codepoint < start) {
                hi = mid;
            } else if (codepoint > end) {
                lo = mid + 1;
            } else {
                const g = try readU32(d, rec + 8) + (codepoint - start);
                return if (g < self.num_glyphs) @intCast(g) else 0;
            }
        }
        return 0;
    }

    pub fn hMetrics(self: *const Font, glyph: GlyphId) HMetrics {
        const d = self.data;
        const n = self.num_h_metrics;
        const base = self.hmtx.offset;
        if (glyph < n) {
            const rec = base + @as(u32, glyph) * 4;
            return .{
                .advance = readU16(d, rec) catch 0,
                .left_side_bearing = readI16(d, rec + 2) catch 0,
            };
        }
        // Monospaced tail: the last advance repeats, only bearings follow.
        const advance = readU16(d, base + (@as(u32, n) - 1) * 4) catch 0;
        const lsb = readI16(d, base + @as(u32, n) * 4 + (@as(u32, glyph) - n) * 2) catch 0;
        return .{ .advance = advance, .left_side_bearing = lsb };
    }

    // -- outlines --------------------------------------------------------------

    fn glyphRange(self: *const Font, glyph: GlyphId) Error!?[2]u32 {
        if (glyph >= self.num_glyphs) return null;
        const d = self.data;
        const g: u32 = glyph;
        var start: u32 = undefined;
        var end: u32 = undefined;
        if (self.long_loca) {
            start = try readU32(d, self.loca.offset + g * 4);
            end = try readU32(d, self.loca.offset + g * 4 + 4);
        } else {
            start = @as(u32, try readU16(d, self.loca.offset + g * 2)) * 2;
            end = @as(u32, try readU16(d, self.loca.offset + g * 2 + 2)) * 2;
        }
        if (end <= start) return null;
        if (end > self.glyf.length) return error.InvalidFont;
        return .{ self.glyf.offset + start, self.glyf.offset + end };
    }

    pub fn glyphBBox(self: *const Font, glyph: GlyphId) Error!BBox {
        const range = try self.glyphRange(glyph) orelse return .{};
        const d = self.data;
        const at = range[0];
        return .{
            .x_min = try readI16(d, at + 2),
            .y_min = try readI16(d, at + 4),
            .x_max = try readI16(d, at + 6),
            .y_max = try readI16(d, at + 8),
        };
    }

    /// Appends the glyph outline (font units, y up) to `shape`.
    pub fn glyphShape(self: *const Font, allocator: Allocator, glyph: GlyphId, shape: *Shape) !void {
        try self.appendGlyph(allocator, glyph, shape, Transform.identity, 0);
    }

    fn appendGlyph(
        self: *const Font,
        allocator: Allocator,
        glyph: GlyphId,
        shape: *Shape,
        xf: Transform,
        depth: u32,
    ) OutlineError!void {
        if (depth > 8) return error.InvalidFont;
        const range = try self.glyphRange(glyph) orelse return;
        const d = self.data;
        const contours = try readI16(d, range[0]);
        if (contours >= 0) {
            try self.appendSimpleGlyph(allocator, range[0], @intCast(contours), shape, xf);
        } else {
            try self.appendCompositeGlyph(allocator, range[0] + 10, shape, xf, depth);
        }
    }

    const Point = struct {
        x: f64,
        y: f64,
        on: bool,
    };

    fn appendSimpleGlyph(
        self: *const Font,
        allocator: Allocator,
        at: u32,
        contour_count: u32,
        shape: *Shape,
        xf: Transform,
    ) !void {
        if (contour_count == 0) return;
        const d = self.data;
        const end_pts = at + 10;
        const point_count: u32 = @as(u32, try readU16(d, end_pts + (contour_count - 1) * 2)) + 1;
        const instr_len = try readU16(d, end_pts + contour_count * 2);
        var cursor: u32 = end_pts + contour_count * 2 + 2 + instr_len;

        const points = try allocator.alloc(Point, point_count);
        defer allocator.free(points);
        const flags = try allocator.alloc(u8, point_count);
        defer allocator.free(flags);

        // Flags with repeat counts.
        var i: u32 = 0;
        while (i < point_count) {
            const flag = try readU8(d, cursor);
            cursor += 1;
            flags[i] = flag;
            i += 1;
            if (flag & 8 != 0) {
                var repeat = try readU8(d, cursor);
                cursor += 1;
                while (repeat > 0 and i < point_count) : (repeat -= 1) {
                    flags[i] = flag;
                    i += 1;
                }
            }
        }

        // X coordinates, then Y coordinates (deltas).
        var value: i32 = 0;
        for (flags, points) |flag, *p| {
            if (flag & 2 != 0) {
                const dx: i32 = try readU8(d, cursor);
                cursor += 1;
                value += if (flag & 16 != 0) dx else -dx;
            } else if (flag & 16 == 0) {
                value += try readI16(d, cursor);
                cursor += 2;
            }
            p.x = @floatFromInt(value);
            p.on = flag & 1 != 0;
        }
        value = 0;
        for (flags, points) |flag, *p| {
            if (flag & 4 != 0) {
                const dy: i32 = try readU8(d, cursor);
                cursor += 1;
                value += if (flag & 32 != 0) dy else -dy;
            } else if (flag & 32 == 0) {
                value += try readI16(d, cursor);
                cursor += 2;
            }
            p.y = @floatFromInt(value);
        }

        for (points) |*p| {
            const t = xf.apply(.{ .x = p.x, .y = p.y });
            p.x = t.x;
            p.y = t.y;
        }

        var first: u32 = 0;
        for (0..contour_count) |c| {
            const last: u32 = try readU16(d, end_pts + @as(u32, @intCast(c)) * 2);
            if (last < first or last >= point_count) return error.InvalidFont;
            try appendContour(allocator, shape, points[first .. last + 1], xf.flipsOrientation());
            first = last + 1;
        }
    }

    fn appendCompositeGlyph(
        self: *const Font,
        allocator: Allocator,
        start: u32,
        shape: *Shape,
        xf: Transform,
        depth: u32,
    ) !void {
        const d = self.data;
        var cursor = start;
        while (true) {
            const flags = try readU16(d, cursor);
            const component = try readU16(d, cursor + 2);
            cursor += 4;

            var dx: f64 = 0;
            var dy: f64 = 0;
            const xy_values = flags & 0x0002 != 0;
            if (flags & 0x0001 != 0) {
                if (xy_values) {
                    dx = @floatFromInt(try readI16(d, cursor));
                    dy = @floatFromInt(try readI16(d, cursor + 2));
                }
                cursor += 4;
            } else {
                if (xy_values) {
                    dx = @floatFromInt(@as(i8, @bitCast(try readU8(d, cursor))));
                    dy = @floatFromInt(@as(i8, @bitCast(try readU8(d, cursor + 1))));
                }
                cursor += 2;
            }
            // Point matching (!xy_values) is rare and not supported: offset 0.

            var local: Transform = .{ .dx = dx, .dy = dy };
            if (flags & 0x0008 != 0) {
                const s = try readF2Dot14(d, cursor);
                local.a = s;
                local.d = s;
                cursor += 2;
            } else if (flags & 0x0040 != 0) {
                local.a = try readF2Dot14(d, cursor);
                local.d = try readF2Dot14(d, cursor + 2);
                cursor += 4;
            } else if (flags & 0x0080 != 0) {
                local.a = try readF2Dot14(d, cursor);
                local.b = try readF2Dot14(d, cursor + 2);
                local.c = try readF2Dot14(d, cursor + 4);
                local.d = try readF2Dot14(d, cursor + 6);
                cursor += 8;
            }

            try self.appendGlyph(allocator, component, shape, xf.combine(local), depth + 1);
            if (flags & 0x0020 == 0) break; // MORE_COMPONENTS
        }
    }

    // -- kerning ---------------------------------------------------------------

    /// Horizontal kerning between two glyphs in font units (usually negative).
    pub fn kerning(self: *const Font, left: GlyphId, right: GlyphId) i16 {
        if (self.gpos) |gpos| {
            if (self.gposKerning(gpos, left, right) catch null) |value| return value;
        }
        if (self.kern) |kern| return self.kernTable(kern, left, right) catch 0;
        return 0;
    }

    fn kernTable(self: *const Font, kern: Table, left: GlyphId, right: GlyphId) Error!i16 {
        const d = self.data;
        const tables = try readU16(d, kern.offset + 2);
        var at = kern.offset + 4;
        for (0..tables) |_| {
            const length = try readU16(d, at + 2);
            const coverage = try readU16(d, at + 4);
            // format 0, horizontal, not cross-stream
            if (coverage >> 8 == 0 and coverage & 0x1 != 0 and coverage & 0x4 == 0) {
                const pairs = try readU16(d, at + 6);
                const key = (@as(u32, left) << 16) | right;
                var lo: u32 = 0;
                var hi: u32 = pairs;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const rec = at + 14 + mid * 6;
                    const k = try readU32(d, rec);
                    if (k < key) lo = mid + 1 else if (k > key) hi = mid else return try readI16(d, rec + 4);
                }
            }
            at += length;
        }
        return 0;
    }

    /// Null when no PairPos subtable covers the left glyph.
    fn gposKerning(self: *const Font, gpos: Table, left: GlyphId, right: GlyphId) Error!?i16 {
        const d = self.data;
        const base = gpos.offset;
        const feature_list = base + try readU16(d, base + 6);
        const lookup_list = base + try readU16(d, base + 8);

        const feature_count = try readU16(d, feature_list);
        for (0..feature_count) |fi| {
            const rec = feature_list + 2 + @as(u32, @intCast(fi)) * 6;
            if (!std.mem.eql(u8, try slice(d, rec, 4), "kern")) continue;
            const feature = feature_list + try readU16(d, rec + 4);
            const lookup_count = try readU16(d, feature + 2);
            for (0..lookup_count) |li| {
                const lookup_index = try readU16(d, feature + 4 + @as(u32, @intCast(li)) * 2);
                const lookup = lookup_list + try readU16(d, lookup_list + 2 + @as(u32, lookup_index) * 2);
                if (try self.lookupPairKerning(lookup, left, right)) |value| return value;
            }
            // Fonts often list one 'kern' feature per script with the same
            // lookups; the first one is enough.
            break;
        }
        return null;
    }

    fn lookupPairKerning(self: *const Font, lookup: u32, left: GlyphId, right: GlyphId) Error!?i16 {
        const d = self.data;
        const lookup_type = try readU16(d, lookup);
        const sub_count = try readU16(d, lookup + 4);
        for (0..sub_count) |si| {
            var sub = lookup + try readU16(d, lookup + 6 + @as(u32, @intCast(si)) * 2);
            var sub_type = lookup_type;
            if (sub_type == 9) { // Extension
                sub_type = try readU16(d, sub + 2);
                sub = sub + try readU32(d, sub + 4);
            }
            if (sub_type != 2) continue;
            if (try self.pairPos(sub, left, right)) |value| return value;
        }
        return null;
    }

    fn pairPos(self: *const Font, sub: u32, left: GlyphId, right: GlyphId) Error!?i16 {
        const d = self.data;
        const format = try readU16(d, sub);
        const coverage = sub + try readU16(d, sub + 2);
        const coverage_index = try coverageIndex(d, coverage, left) orelse return null;
        const vf1 = try readU16(d, sub + 4);
        const vf2 = try readU16(d, sub + 6);
        const size1 = valueRecordSize(vf1);
        const size2 = valueRecordSize(vf2);

        switch (format) {
            1 => {
                const set_count = try readU16(d, sub + 8);
                if (coverage_index >= set_count) return null;
                const pair_set = sub + try readU16(d, sub + 10 + coverage_index * 2);
                const pair_count = try readU16(d, pair_set);
                const record_size = 2 + size1 + size2;
                var lo: u32 = 0;
                var hi: u32 = pair_count;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    const rec = pair_set + 2 + mid * record_size;
                    const second = try readU16(d, rec);
                    if (second < right) lo = mid + 1 else if (second > right) hi = mid else {
                        return try xAdvance(d, rec + 2, vf1);
                    }
                }
                return 0;
            },
            2 => {
                const class_def1 = sub + try readU16(d, sub + 8);
                const class_def2 = sub + try readU16(d, sub + 10);
                const class1_count: u32 = try readU16(d, sub + 12);
                const class2_count: u32 = try readU16(d, sub + 14);
                const c1 = try classOf(d, class_def1, left);
                const c2 = try classOf(d, class_def2, right);
                if (c1 >= class1_count or c2 >= class2_count) return 0;
                const rec = sub + 16 + (c1 * class2_count + c2) * (size1 + size2);
                return try xAdvance(d, rec, vf1);
            },
            else => return null,
        }
    }
};

// -- outline helpers -----------------------------------------------------------

const Transform = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,

    const identity: Transform = .{};

    fn apply(t: Transform, p: Vec2) Vec2 {
        return .{
            .x = t.a * p.x + t.c * p.y + t.dx,
            .y = t.b * p.x + t.d * p.y + t.dy,
        };
    }

    /// self ∘ inner: applies `inner` first.
    fn combine(self: Transform, inner: Transform) Transform {
        return .{
            .a = self.a * inner.a + self.c * inner.b,
            .b = self.b * inner.a + self.d * inner.b,
            .c = self.a * inner.c + self.c * inner.d,
            .d = self.b * inner.c + self.d * inner.d,
            .dx = self.a * inner.dx + self.c * inner.dy + self.dx,
            .dy = self.b * inner.dx + self.d * inner.dy + self.dy,
        };
    }

    fn flipsOrientation(self: Transform) bool {
        return self.a * self.d - self.b * self.c < 0;
    }
};

/// TrueType contour (on/off-curve points, implied midpoints) -> edges.
fn appendContour(allocator: Allocator, shape: *Shape, pts: []const Font.Point, reverse: bool) !void {
    const n = pts.len;
    if (n < 2) return;

    var contour = try shape.addContour(allocator);

    const p = struct {
        fn v(pt: Font.Point) Vec2 {
            return .{ .x = pt.x, .y = pt.y };
        }
    }.v;

    var start: Vec2 = undefined;
    var first: usize = 0;
    var count: usize = n;
    if (pts[0].on) {
        start = p(pts[0]);
        first = 1;
        count = n - 1;
    } else if (pts[n - 1].on) {
        start = p(pts[n - 1]);
        first = 0;
        count = n - 1;
    } else {
        start = p(pts[0]).mid(p(pts[n - 1]));
        first = 0;
        count = n;
    }

    var cur = start;
    var ctrl: ?Vec2 = null;
    for (0..count) |k| {
        const pt = pts[(first + k) % n];
        const pos = p(pt);
        if (pt.on) {
            if (ctrl) |c| try contour.addQuad(allocator, cur, c, pos) else try contour.addLine(allocator, cur, pos);
            cur = pos;
            ctrl = null;
        } else {
            if (ctrl) |c| {
                const m = c.mid(pos);
                try contour.addQuad(allocator, cur, c, m);
                cur = m;
            }
            ctrl = pos;
        }
    }
    if (ctrl) |c| try contour.addQuad(allocator, cur, c, start) else try contour.addLine(allocator, cur, start);

    if (contour.edges.items.len == 0) {
        shape.popContour(allocator);
        return;
    }
    if (reverse) contour.reverse();
}

// -- OpenType layout helpers --------------------------------------------------

fn coverageIndex(d: []const u8, coverage: u32, glyph: GlyphId) Error!?u32 {
    const format = try readU16(d, coverage);
    const count: u32 = try readU16(d, coverage + 2);
    switch (format) {
        1 => {
            var lo: u32 = 0;
            var hi: u32 = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const g = try readU16(d, coverage + 4 + mid * 2);
                if (g < glyph) lo = mid + 1 else if (g > glyph) hi = mid else return mid;
            }
            return null;
        },
        2 => {
            var lo: u32 = 0;
            var hi: u32 = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = coverage + 4 + mid * 6;
                const start = try readU16(d, rec);
                const end = try readU16(d, rec + 2);
                if (glyph < start) hi = mid else if (glyph > end) lo = mid + 1 else {
                    return @as(u32, try readU16(d, rec + 4)) + (glyph - start);
                }
            }
            return null;
        },
        else => return null,
    }
}

fn classOf(d: []const u8, class_def: u32, glyph: GlyphId) Error!u32 {
    const format = try readU16(d, class_def);
    switch (format) {
        1 => {
            const start = try readU16(d, class_def + 2);
            const count = try readU16(d, class_def + 4);
            if (glyph < start or glyph - start >= count) return 0;
            return try readU16(d, class_def + 6 + @as(u32, glyph - start) * 2);
        },
        2 => {
            const count: u32 = try readU16(d, class_def + 2);
            var lo: u32 = 0;
            var hi: u32 = count;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                const rec = class_def + 4 + mid * 6;
                const start = try readU16(d, rec);
                const end = try readU16(d, rec + 2);
                if (glyph < start) hi = mid else if (glyph > end) lo = mid + 1 else return try readU16(d, rec + 4);
            }
            return 0;
        },
        else => return 0,
    }
}

fn valueRecordSize(format: u16) u32 {
    return 2 * @as(u32, @popCount(format & 0xFF));
}

/// XAdvance from a ValueRecord, or 0 when the format has none.
fn xAdvance(d: []const u8, record: u32, format: u16) Error!i16 {
    if (format & 0x0004 == 0) return 0;
    // XPlacement and YPlacement precede XAdvance when present.
    const skip = 2 * @as(u32, @popCount(format & 0x0003));
    return try readI16(d, record + skip);
}

// -- binary readers ------------------------------------------------------------

fn findTable(data: []const u8, tag: *const [4]u8) Error!?Table {
    const count = try readU16(data, 4);
    for (0..count) |i| {
        const rec: u32 = 12 + @as(u32, @intCast(i)) * 16;
        if (std.mem.eql(u8, try slice(data, rec, 4), tag)) {
            const offset = try readU32(data, rec + 8);
            const length = try readU32(data, rec + 12);
            if (@as(u64, offset) + length > data.len) return error.InvalidFont;
            return .{ .offset = offset, .length = length };
        }
    }
    return null;
}

fn slice(d: []const u8, at: u32, len: u32) Error![]const u8 {
    if (@as(u64, at) + len > d.len) return error.InvalidFont;
    return d[at..][0..len];
}

fn readU8(d: []const u8, at: u32) Error!u8 {
    if (at >= d.len) return error.InvalidFont;
    return d[at];
}

fn readU16(d: []const u8, at: u32) Error!u16 {
    return std.mem.readInt(u16, (try slice(d, at, 2))[0..2], .big);
}

fn readI16(d: []const u8, at: u32) Error!i16 {
    return @bitCast(try readU16(d, at));
}

fn readU32(d: []const u8, at: u32) Error!u32 {
    return std.mem.readInt(u32, (try slice(d, at, 4))[0..4], .big);
}

fn readF2Dot14(d: []const u8, at: u32) Error!f64 {
    return @as(f64, @floatFromInt(try readI16(d, at))) / 16384.0;
}
