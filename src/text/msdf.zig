//! Multi-channel signed distance field generator (MTSDF: RGB = MSDF,
//! A = true SDF). Based on msdfgen's classic generator with pseudo-distances,
//! plus two corrections:
//!
//! - sign correction: the inside/outside sign is taken from the nonzero
//!   winding of the outline, which keeps overlapping contours (common in
//!   composite glyphs) and reversed contours correct;
//! - clash correction (msdfgen msdfErrorCorrection): texels whose channels
//!   disagree with a neighbour enough to create interpolation artifacts are
//!   flattened to their median.

const std = @import("std");
const shape_mod = @import("shape.zig");

const Allocator = std.mem.Allocator;
const Vec2 = shape_mod.Vec2;
const Shape = shape_mod.Shape;
const Edge = shape_mod.Edge;
const EdgeColor = shape_mod.EdgeColor;
const SignedDistance = shape_mod.SignedDistance;

/// Maps shape coordinates to pixels: pixel = scale * (shape + translate).
pub const Projection = struct {
    scale: f64,
    translate: Vec2,

    pub fn unproject(self: Projection, px: Vec2) Vec2 {
        return .{ .x = px.x / self.scale - self.translate.x, .y = px.y / self.scale - self.translate.y };
    }
};

/// Fills `out` (width*height*4 floats, rows bottom-up) with distances mapped
/// to distance/range + 0.5, i.e. 0.5 on the outline and above it inside.
/// `range` is the full width of the distance range in shape units.
pub fn generate(
    allocator: Allocator,
    shape: *const Shape,
    out: []f32,
    width: usize,
    height: usize,
    range: f64,
    projection: Projection,
) !void {
    std.debug.assert(out.len == width * height * 4);

    var segments: std.ArrayList([2]Vec2) = .empty;
    defer segments.deinit(allocator);
    try flatten(allocator, shape, &segments);

    for (0..height) |y| {
        for (0..width) |x| {
            const p = projection.unproject(.{
                .x = @as(f64, @floatFromInt(x)) + 0.5,
                .y = @as(f64, @floatFromInt(y)) + 0.5,
            });
            const texel = sample(shape, segments.items, p);
            const o = out[(y * width + x) * 4 ..][0..4];
            for (0..4) |ch| o[ch] = @floatCast(texel[ch] / range + 0.5);
        }
    }

    const px_range = range * projection.scale;
    try correctClashes(allocator, out, width, height, 1.001 / px_range);
}

const Nearest = struct {
    distance: SignedDistance = .{},
    edge: ?*const Edge = null,
    param: f64 = 0,

    fn consider(self: *Nearest, edge: *const Edge, d: shape_mod.EdgeDistance) void {
        if (d.distance.lessThan(self.distance)) {
            self.distance = d.distance;
            self.edge = edge;
            self.param = d.param;
        }
    }

    fn pseudo(self: *Nearest, p: Vec2) f64 {
        if (self.edge) |e| e.distanceToPseudoDistance(&self.distance, p, self.param);
        return self.distance.distance;
    }
};

/// Signed distances (shape units) for R, G, B and the true distance in A.
fn sample(shape: *const Shape, segments: []const [2]Vec2, p: Vec2) [4]f64 {
    var r: Nearest = .{};
    var g: Nearest = .{};
    var b: Nearest = .{};
    var all: SignedDistance = .{};

    for (shape.contours.items) |*contour| {
        for (contour.edges.items) |*edge| {
            const d = edge.signedDistance(p);
            if (edge.color & EdgeColor.red != 0) r.consider(edge, d);
            if (edge.color & EdgeColor.green != 0) g.consider(edge, d);
            if (edge.color & EdgeColor.blue != 0) b.consider(edge, d);
            if (d.distance.lessThan(all)) all = d.distance;
        }
    }

    var result = [4]f64{ r.pseudo(p), g.pseudo(p), b.pseudo(p), all.distance };

    // Sign from the fill (nonzero winding).
    const inside = winding(segments, p) != 0;
    const sign: f64 = if (inside) 1 else -1;
    result[3] = sign * @abs(result[3]);
    const med = median(result[0], result[1], result[2]);
    if ((med > 0) != inside or med == 0) {
        // The channels would put this texel on the wrong side: fall back to
        // the true distance for all of them.
        result[0] = result[3];
        result[1] = result[3];
        result[2] = result[3];
    }
    return result;
}

fn median(a: f64, b: f64, c: f64) f64 {
    return @max(@min(a, b), @min(@max(a, b), c));
}

fn medianF32(a: f32, b: f32, c: f32) f32 {
    return @max(@min(a, b), @min(@max(a, b), c));
}

/// Polyline approximation of the outline, only for the winding test.
fn flatten(allocator: Allocator, shape: *const Shape, out: *std.ArrayList([2]Vec2)) !void {
    for (shape.contours.items) |contour| {
        for (contour.edges.items) |*edge| {
            switch (edge.kind) {
                .line => try out.append(allocator, .{ edge.start(), edge.end() }),
                .quad => {
                    const steps = 16;
                    var prev = edge.start();
                    for (1..steps + 1) |i| {
                        const t = @as(f64, @floatFromInt(i)) / steps;
                        const next = if (i == steps) edge.end() else edge.point(t);
                        try out.append(allocator, .{ prev, next });
                        prev = next;
                    }
                },
            }
        }
    }
}

/// Nonzero winding number of the outline around `p` (ray towards +x).
fn winding(segments: []const [2]Vec2, p: Vec2) i32 {
    var w: i32 = 0;
    for (segments) |s| {
        const a = s[0];
        const b = s[1];
        if (a.y <= p.y) {
            if (b.y > p.y and b.sub(a).cross(p.sub(a)) > 0) w += 1;
        } else {
            if (b.y <= p.y and b.sub(a).cross(p.sub(a)) < 0) w -= 1;
        }
    }
    return w;
}

fn detectClash(a: []const f32, b: []const f32, threshold: f32) bool {
    // Sort channel pairs by absolute difference, biggest first.
    var a0 = a[0];
    var a1 = a[1];
    var a2 = a[2];
    var b0 = b[0];
    var b1 = b[1];
    var b2 = b[2];
    if (@abs(b0 - a0) < @abs(b1 - a1)) {
        std.mem.swap(f32, &a0, &a1);
        std.mem.swap(f32, &b0, &b1);
    }
    if (@abs(b1 - a1) < @abs(b2 - a2)) {
        std.mem.swap(f32, &a1, &a2);
        std.mem.swap(f32, &b1, &b2);
        if (@abs(b0 - a0) < @abs(b1 - a1)) {
            std.mem.swap(f32, &a0, &a1);
            std.mem.swap(f32, &b0, &b1);
        }
    }
    return @abs(b1 - a1) >= threshold and
        !(b0 == b1 and b0 == b2) and // the other texel was already equalized
        @abs(a2 - 0.5) >= @abs(b2 - 0.5); // flag only the texel farther from the edge
}

fn correctClashes(allocator: Allocator, data: []f32, width: usize, height: usize, threshold_f64: f64) !void {
    const threshold: f32 = @floatCast(threshold_f64);
    var clashes: std.ArrayList(usize) = .empty;
    defer clashes.deinit(allocator);

    const at = struct {
        fn f(d: []f32, w: usize, x: usize, y: usize) []f32 {
            return d[(y * w + x) * 4 ..][0..3];
        }
    }.f;

    // Direct neighbours.
    for (0..height) |y| {
        for (0..width) |x| {
            const c = at(data, width, x, y);
            if ((x > 0 and detectClash(c, at(data, width, x - 1, y), threshold)) or
                (x + 1 < width and detectClash(c, at(data, width, x + 1, y), threshold)) or
                (y > 0 and detectClash(c, at(data, width, x, y - 1), threshold)) or
                (y + 1 < height and detectClash(c, at(data, width, x, y + 1), threshold)))
            {
                try clashes.append(allocator, y * width + x);
            }
        }
    }
    flattenTexels(data, clashes.items);

    // Diagonal neighbours.
    clashes.clearRetainingCapacity();
    const diag = threshold * std.math.sqrt2;
    for (0..height) |y| {
        for (0..width) |x| {
            const c = at(data, width, x, y);
            if ((x > 0 and y > 0 and detectClash(c, at(data, width, x - 1, y - 1), diag)) or
                (x + 1 < width and y > 0 and detectClash(c, at(data, width, x + 1, y - 1), diag)) or
                (x > 0 and y + 1 < height and detectClash(c, at(data, width, x - 1, y + 1), diag)) or
                (x + 1 < width and y + 1 < height and detectClash(c, at(data, width, x + 1, y + 1), diag)))
            {
                try clashes.append(allocator, y * width + x);
            }
        }
    }
    flattenTexels(data, clashes.items);
}

fn flattenTexels(data: []f32, indices: []const usize) void {
    for (indices) |i| {
        const t = data[i * 4 ..][0..3];
        const m = medianF32(t[0], t[1], t[2]);
        t[0] = m;
        t[1] = m;
        t[2] = m;
    }
}

test "square MSDF: inside > 0.5, outside < 0.5" {
    const allocator = std.testing.allocator;
    var shape: Shape = .{};
    defer shape.deinit(allocator);
    // Clockwise square (TrueType convention), 0..10.
    const c = try shape.addContour(allocator);
    try c.addLine(allocator, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 10 });
    try c.addLine(allocator, .{ .x = 0, .y = 10 }, .{ .x = 10, .y = 10 });
    try c.addLine(allocator, .{ .x = 10, .y = 10 }, .{ .x = 10, .y = 0 });
    try c.addLine(allocator, .{ .x = 10, .y = 0 }, .{ .x = 0, .y = 0 });
    try shape.colorEdges(allocator, 3.0, 0);

    const w = 16;
    const h = 16;
    var out: [w * h * 4]f32 = undefined;
    // 1 shape unit per pixel, square at pixels 3..13.
    try generate(allocator, &shape, &out, w, h, 4, .{ .scale = 1, .translate = .{ .x = 3, .y = 3 } });

    const texel = struct {
        fn f(o: []const f32, x: usize, y: usize) f32 {
            const t = o[(y * w + x) * 4 ..][0..3];
            return medianF32(t[0], t[1], t[2]);
        }
    }.f;
    try std.testing.expect(texel(&out, 8, 8) > 0.5);
    try std.testing.expect(texel(&out, 1, 1) < 0.5);
    try std.testing.expect(texel(&out, 14, 8) < 0.5);
}
