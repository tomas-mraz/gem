//! Vector glyph shape: contours of line and quadratic edges, signed distance
//! queries and MSDF edge coloring. Follows the algorithms of msdfgen by
//! Viktor Chlumský (https://github.com/Chlumsky/msdfgen), reduced to the
//! segment types TrueType uses.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Vec2 = struct {
    x: f64,
    y: f64,

    pub fn add(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn scale(a: Vec2, s: f64) Vec2 {
        return .{ .x = a.x * s, .y = a.y * s };
    }
    pub fn dot(a: Vec2, b: Vec2) f64 {
        return a.x * b.x + a.y * b.y;
    }
    pub fn cross(a: Vec2, b: Vec2) f64 {
        return a.x * b.y - a.y * b.x;
    }
    pub fn length(a: Vec2) f64 {
        return @sqrt(a.x * a.x + a.y * a.y);
    }
    pub fn normalize(a: Vec2) Vec2 {
        const len = a.length();
        if (len == 0) return .{ .x = 0, .y = 1 };
        return .{ .x = a.x / len, .y = a.y / len };
    }
    /// Unit normal (y, -x) — msdfgen getOrthonormal(polarity = false).
    pub fn orthonormal(a: Vec2) Vec2 {
        const len = a.length();
        if (len == 0) return .{ .x = 0, .y = -1 };
        return .{ .x = a.y / len, .y = -a.x / len };
    }
    pub fn mid(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = (a.x + b.x) * 0.5, .y = (a.y + b.y) * 0.5 };
    }
    pub fn lerp(a: Vec2, b: Vec2, t: f64) Vec2 {
        return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
    }
    pub fn eql(a: Vec2, b: Vec2) bool {
        return a.x == b.x and a.y == b.y;
    }
};

/// Channel mask of an edge.
pub const EdgeColor = struct {
    pub const black: u8 = 0;
    pub const red: u8 = 1;
    pub const green: u8 = 2;
    pub const yellow: u8 = 3;
    pub const blue: u8 = 4;
    pub const magenta: u8 = 5;
    pub const cyan: u8 = 6;
    pub const white: u8 = 7;
};

/// Signed distance with the msdfgen tie-breaker: for equal distances the
/// edge that is more orthogonal to the query direction (smaller dot) wins.
pub const SignedDistance = struct {
    distance: f64 = -std.math.floatMax(f64),
    dot: f64 = 1,

    pub fn lessThan(a: SignedDistance, b: SignedDistance) bool {
        const ad = @abs(a.distance);
        const bd = @abs(b.distance);
        return ad < bd or (ad == bd and a.dot < b.dot);
    }
};

pub const EdgeDistance = struct {
    distance: SignedDistance,
    /// Curve parameter of the closest point; outside [0, 1] when the closest
    /// point is an endpoint approached from beyond the edge.
    param: f64,
};

pub const Edge = struct {
    kind: Kind,
    p: [3]Vec2,
    color: u8 = EdgeColor.white,

    pub const Kind = enum { line, quad };

    pub fn line(a: Vec2, b: Vec2) Edge {
        return .{ .kind = .line, .p = .{ a, b, b } };
    }

    pub fn quad(a: Vec2, c: Vec2, b: Vec2) Edge {
        return .{ .kind = .quad, .p = .{ a, c, b } };
    }

    pub fn start(self: *const Edge) Vec2 {
        return self.p[0];
    }

    pub fn end(self: *const Edge) Vec2 {
        return switch (self.kind) {
            .line => self.p[1],
            .quad => self.p[2],
        };
    }

    pub fn point(self: *const Edge, t: f64) Vec2 {
        return switch (self.kind) {
            .line => self.p[0].lerp(self.p[1], t),
            .quad => self.p[0].lerp(self.p[1], t).lerp(self.p[1].lerp(self.p[2], t), t),
        };
    }

    pub fn direction(self: *const Edge, t: f64) Vec2 {
        switch (self.kind) {
            .line => return self.p[1].sub(self.p[0]),
            .quad => {
                const tangent = self.p[1].sub(self.p[0]).lerp(self.p[2].sub(self.p[1]), t);
                if (tangent.x == 0 and tangent.y == 0) return self.p[2].sub(self.p[0]);
                return tangent;
            },
        }
    }

    pub fn signedDistance(self: *const Edge, origin: Vec2) EdgeDistance {
        return switch (self.kind) {
            .line => self.lineDistance(origin),
            .quad => self.quadDistance(origin),
        };
    }

    fn lineDistance(self: *const Edge, origin: Vec2) EdgeDistance {
        const aq = origin.sub(self.p[0]);
        const ab = self.p[1].sub(self.p[0]);
        const param = aq.dot(ab) / ab.dot(ab);
        const eq = (if (param > 0.5) self.p[1] else self.p[0]).sub(origin);
        const endpoint_distance = eq.length();
        if (param > 0 and param < 1) {
            const ortho = ab.orthonormal().dot(aq);
            if (@abs(ortho) < endpoint_distance) {
                return .{ .distance = .{ .distance = ortho, .dot = 0 }, .param = param };
            }
        }
        return .{
            .distance = .{
                .distance = nonZeroSign(aq.cross(ab)) * endpoint_distance,
                .dot = @abs(ab.normalize().dot(eq.normalize())),
            },
            .param = param,
        };
    }

    fn quadDistance(self: *const Edge, origin: Vec2) EdgeDistance {
        const p0 = self.p[0];
        const p1 = self.p[1];
        const p2 = self.p[2];
        const qa = p0.sub(origin);
        const ab = p1.sub(p0);
        const br = p2.sub(p1).sub(ab);
        const a = br.dot(br);
        const b = 3 * ab.dot(br);
        const c = 2 * ab.dot(ab) + qa.dot(br);
        const d = qa.dot(ab);
        var roots: [3]f64 = undefined;
        const solutions = solveCubic(&roots, a, b, c, d);

        var ep_dir = self.direction(0);
        var min_distance = nonZeroSign(ep_dir.cross(qa)) * qa.length();
        var param = -qa.dot(ep_dir) / ep_dir.dot(ep_dir);
        {
            ep_dir = self.direction(1);
            const bq = p2.sub(origin);
            const distance = bq.length();
            if (distance < @abs(min_distance)) {
                min_distance = nonZeroSign(ep_dir.cross(bq)) * distance;
                param = origin.sub(p1).dot(ep_dir) / ep_dir.dot(ep_dir);
            }
        }
        for (roots[0..solutions]) |t| {
            if (t > 0 and t < 1) {
                const qe = qa.add(ab.scale(2 * t)).add(br.scale(t * t));
                const distance = qe.length();
                if (distance <= @abs(min_distance)) {
                    min_distance = nonZeroSign(ab.add(br.scale(t)).cross(qe)) * distance;
                    param = t;
                }
            }
        }

        if (param >= 0 and param <= 1) {
            return .{ .distance = .{ .distance = min_distance, .dot = 0 }, .param = param };
        }
        if (param < 0.5) {
            return .{
                .distance = .{ .distance = min_distance, .dot = @abs(self.direction(0).normalize().dot(qa.normalize())) },
                .param = param,
            };
        }
        return .{
            .distance = .{ .distance = min_distance, .dot = @abs(self.direction(1).normalize().dot(p2.sub(origin).normalize())) },
            .param = param,
        };
    }

    /// Replaces an endpoint distance by the distance to the edge's tangent
    /// line extended past that endpoint (msdfgen pseudo-distance).
    pub fn distanceToPseudoDistance(self: *const Edge, distance: *SignedDistance, origin: Vec2, param: f64) void {
        if (param < 0) {
            const dir = self.direction(0).normalize();
            const aq = origin.sub(self.start());
            if (aq.dot(dir) < 0) {
                const pseudo = aq.cross(dir);
                if (@abs(pseudo) <= @abs(distance.distance)) {
                    distance.distance = pseudo;
                    distance.dot = 0;
                }
            }
        } else if (param > 1) {
            const dir = self.direction(1).normalize();
            const bq = origin.sub(self.end());
            if (bq.dot(dir) > 0) {
                const pseudo = bq.cross(dir);
                if (@abs(pseudo) <= @abs(distance.distance)) {
                    distance.distance = pseudo;
                    distance.dot = 0;
                }
            }
        }
    }

    pub fn splitInThirds(self: *const Edge) [3]Edge {
        const third = 1.0 / 3.0;
        const two_thirds = 2.0 / 3.0;
        switch (self.kind) {
            .line => {
                const a = self.point(third);
                const b = self.point(two_thirds);
                return .{
                    withColor(line(self.p[0], a), self.color),
                    withColor(line(a, b), self.color),
                    withColor(line(b, self.p[1]), self.color),
                };
            },
            .quad => {
                const p = self.p;
                const a = self.point(third);
                const b = self.point(two_thirds);
                return .{
                    withColor(quad(p[0], p[0].lerp(p[1], third), a), self.color),
                    withColor(quad(a, p[0].lerp(p[1], 5.0 / 9.0).lerp(p[1].lerp(p[2], 4.0 / 9.0), 0.5), b), self.color),
                    withColor(quad(b, p[1].lerp(p[2], two_thirds), p[2]), self.color),
                };
            },
        }
    }

    fn withColor(e: Edge, color: u8) Edge {
        var out = e;
        out.color = color;
        return out;
    }

    fn reversed(self: *const Edge) Edge {
        return switch (self.kind) {
            .line => withColor(line(self.p[1], self.p[0]), self.color),
            .quad => withColor(quad(self.p[2], self.p[1], self.p[0]), self.color),
        };
    }

    /// Extends `min`/`max` with the edge's bounding box (exact for quads).
    pub fn bounds(self: *const Edge, min: *Vec2, max: *Vec2) void {
        includePoint(min, max, self.start());
        includePoint(min, max, self.end());
        if (self.kind == .quad) {
            const p = self.p;
            const d0 = p[1].sub(p[0]);
            const d1 = p[2].sub(p[1]).sub(d0);
            if (d1.x != 0) {
                const t = -d0.x / d1.x;
                if (t > 0 and t < 1) includePoint(min, max, self.point(t));
            }
            if (d1.y != 0) {
                const t = -d0.y / d1.y;
                if (t > 0 and t < 1) includePoint(min, max, self.point(t));
            }
        }
    }
};

fn includePoint(min: *Vec2, max: *Vec2, p: Vec2) void {
    min.x = @min(min.x, p.x);
    min.y = @min(min.y, p.y);
    max.x = @max(max.x, p.x);
    max.y = @max(max.y, p.y);
}

pub const Contour = struct {
    edges: std.ArrayList(Edge) = .empty,

    pub fn deinit(self: *Contour, allocator: Allocator) void {
        self.edges.deinit(allocator);
    }

    pub fn addLine(self: *Contour, allocator: Allocator, a: Vec2, b: Vec2) !void {
        if (a.eql(b)) return;
        try self.edges.append(allocator, Edge.line(a, b));
    }

    pub fn addQuad(self: *Contour, allocator: Allocator, a: Vec2, c: Vec2, b: Vec2) !void {
        if (a.eql(b)) return;
        // Degenerate control points make the quad a straight line.
        if (c.eql(a) or c.eql(b) or @abs(c.sub(a).cross(b.sub(a))) < 1e-12) {
            return self.addLine(allocator, a, b);
        }
        try self.edges.append(allocator, Edge.quad(a, c, b));
    }

    pub fn reverse(self: *Contour) void {
        std.mem.reverse(Edge, self.edges.items);
        for (self.edges.items) |*e| e.* = e.reversed();
    }
};

pub const Shape = struct {
    contours: std.ArrayList(Contour) = .empty,

    pub fn deinit(self: *Shape, allocator: Allocator) void {
        for (self.contours.items) |*c| c.deinit(allocator);
        self.contours.deinit(allocator);
    }

    pub fn addContour(self: *Shape, allocator: Allocator) !*Contour {
        try self.contours.append(allocator, .{});
        return &self.contours.items[self.contours.items.len - 1];
    }

    pub fn popContour(self: *Shape, allocator: Allocator) void {
        var c = self.contours.pop() orelse return;
        c.deinit(allocator);
    }

    pub fn edgeCount(self: *const Shape) usize {
        var n: usize = 0;
        for (self.contours.items) |c| n += c.edges.items.len;
        return n;
    }

    pub fn isEmpty(self: *const Shape) bool {
        return self.edgeCount() == 0;
    }

    pub fn bounds(self: *const Shape) struct { min: Vec2, max: Vec2 } {
        const inf = std.math.floatMax(f64);
        var min: Vec2 = .{ .x = inf, .y = inf };
        var max: Vec2 = .{ .x = -inf, .y = -inf };
        for (self.contours.items) |c| {
            for (c.edges.items) |*e| e.bounds(&min, &max);
        }
        return .{ .min = min, .max = max };
    }

    /// msdfgen edgeColoringSimple: assigns channel masks so that every sharp
    /// corner sits between edges of different colors.
    pub fn colorEdges(self: *Shape, allocator: Allocator, angle_threshold: f64, seed_in: u64) !void {
        var seed = seed_in;
        const cross_threshold = @sin(angle_threshold);
        var corners: std.ArrayList(usize) = .empty;
        defer corners.deinit(allocator);

        for (self.contours.items) |*contour| {
            const edges = contour.edges.items;
            corners.clearRetainingCapacity();
            if (edges.len == 0) continue;

            var prev_dir = edges[edges.len - 1].direction(1);
            for (edges, 0..) |*edge, index| {
                if (isCorner(prev_dir.normalize(), edge.direction(0).normalize(), cross_threshold)) {
                    try corners.append(allocator, index);
                }
                prev_dir = edge.direction(1);
            }

            if (corners.items.len == 0) {
                // Smooth contour.
                for (edges) |*e| e.color = EdgeColor.white;
            } else if (corners.items.len == 1) {
                // "Teardrop": one corner, three colors around the contour.
                var colors = [3]u8{ EdgeColor.white, EdgeColor.white, EdgeColor.white };
                switchColor(&colors[0], &seed, EdgeColor.black);
                colors[2] = colors[0];
                switchColor(&colors[2], &seed, EdgeColor.black);
                const corner = corners.items[0];
                const m = edges.len;
                if (m >= 3) {
                    for (0..m) |i| {
                        const fi: f64 = @floatFromInt(i);
                        const fm: f64 = @floatFromInt(m - 1);
                        const idx: i64 = @intFromFloat(@floor(3.0 + 2.875 * fi / fm - 1.4375 + 0.5));
                        edges[(corner + i) % m].color = colors[@intCast(idx - 2)];
                    }
                } else {
                    // Fewer than three edges: split them into thirds.
                    var parts: [6]Edge = undefined;
                    var part_count: usize = 0;
                    const first = edges[0].splitInThirds();
                    if (m >= 2) {
                        const second = edges[1].splitInThirds();
                        // Order the six parts starting at the corner.
                        const ordered = if (corner == 0) first ++ second else second ++ first;
                        parts = ordered;
                        part_count = 6;
                        parts[0].color = colors[0];
                        parts[1].color = colors[0];
                        parts[2].color = colors[1];
                        parts[3].color = colors[1];
                        parts[4].color = colors[2];
                        parts[5].color = colors[2];
                    } else {
                        parts[0] = first[0];
                        parts[1] = first[1];
                        parts[2] = first[2];
                        part_count = 3;
                        parts[0].color = colors[0];
                        parts[1].color = colors[1];
                        parts[2].color = colors[2];
                    }
                    contour.edges.clearRetainingCapacity();
                    try contour.edges.appendSlice(allocator, parts[0..part_count]);
                }
            } else {
                // Multiple corners: switch color at every corner.
                const corner_count = corners.items.len;
                var spline: usize = 0;
                const start_index = corners.items[0];
                const m = edges.len;
                var color: u8 = EdgeColor.white;
                switchColor(&color, &seed, EdgeColor.black);
                const initial = color;
                for (0..m) |i| {
                    const index = (start_index + i) % m;
                    if (spline + 1 < corner_count and corners.items[spline + 1] == index) {
                        spline += 1;
                        const banned: u8 = if (spline == corner_count - 1) initial else EdgeColor.black;
                        switchColor(&color, &seed, banned);
                    }
                    edges[index].color = color;
                }
            }
        }
    }
};

fn isCorner(a: Vec2, b: Vec2, cross_threshold: f64) bool {
    return a.dot(b) <= 0 or @abs(a.cross(b)) > cross_threshold;
}

fn switchColor(color: *u8, seed: *u64, banned: u8) void {
    const combined = color.* & banned;
    if (combined == EdgeColor.red or combined == EdgeColor.green or combined == EdgeColor.blue) {
        color.* = combined ^ EdgeColor.white;
        return;
    }
    if (color.* == EdgeColor.black or color.* == EdgeColor.white) {
        const start = [3]u8{ EdgeColor.cyan, EdgeColor.magenta, EdgeColor.yellow };
        color.* = start[@intCast(seed.* % 3)];
        seed.* /= 3;
        return;
    }
    const shifted: u32 = @as(u32, color.*) << @intCast(1 + (seed.* & 1));
    color.* = @intCast((shifted | (shifted >> 3)) & EdgeColor.white);
    seed.* >>= 1;
}

fn nonZeroSign(x: f64) f64 {
    return if (x > 0) 1 else -1;
}

// -- polynomial solvers (msdfgen equation-solver) ------------------------------

fn solveQuadratic(x: *[3]f64, a: f64, b: f64, c: f64) usize {
    if (a == 0 or @abs(b) > 1e12 * @abs(a)) {
        if (b == 0) return 0;
        x[0] = -c / b;
        return 1;
    }
    var dscr = b * b - 4 * a * c;
    if (dscr > 0) {
        dscr = @sqrt(dscr);
        x[0] = (-b + dscr) / (2 * a);
        x[1] = (-b - dscr) / (2 * a);
        return 2;
    } else if (dscr == 0) {
        x[0] = -b / (2 * a);
        return 1;
    }
    return 0;
}

fn solveCubicNormed(x: *[3]f64, a_in: f64, b: f64, c: f64) usize {
    var a = a_in;
    const a2 = a * a;
    var q = (1.0 / 9.0) * (a2 - 3 * b);
    const r = (1.0 / 54.0) * (a * (2 * a2 - 9 * b) + 27 * c);
    const r2 = r * r;
    const q3 = q * q * q;
    a *= 1.0 / 3.0;
    if (r2 < q3) {
        var t = r / @sqrt(q3);
        if (t < -1) t = -1;
        if (t > 1) t = 1;
        t = std.math.acos(t);
        q = -2 * @sqrt(q);
        x[0] = q * @cos((1.0 / 3.0) * t) - a;
        x[1] = q * @cos((1.0 / 3.0) * (t + 2 * std.math.pi)) - a;
        x[2] = q * @cos((1.0 / 3.0) * (t - 2 * std.math.pi)) - a;
        return 3;
    }
    const u_sign: f64 = if (r < 0) 1 else -1;
    const u = u_sign * std.math.pow(f64, @abs(r) + @sqrt(r2 - q3), 1.0 / 3.0);
    const v = if (u == 0) 0 else q / u;
    x[0] = (u + v) - a;
    if (u == v or @abs(u - v) < 1e-12 * @abs(u + v)) {
        x[1] = -0.5 * (u + v) - a;
        return 2;
    }
    return 1;
}

pub fn solveCubic(x: *[3]f64, a: f64, b: f64, c: f64, d: f64) usize {
    if (a != 0) {
        const bn = b / a;
        if (@abs(bn) < 1e6) return solveCubicNormed(x, bn, c / a, d / a);
    }
    return solveQuadratic(x, b, c, d);
}

test "line signed distance sign: clockwise square is positive inside" {
    // TrueType outer contours are clockwise (y up).
    const e = Edge.line(.{ .x = 0, .y = 0 }, .{ .x = 0, .y = 1 });
    const d = e.signedDistance(.{ .x = 0.5, .y = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), d.distance.distance, 1e-9);
}

test "quad distance matches sampled distance" {
    const e = Edge.quad(.{ .x = 0, .y = 0 }, .{ .x = 1, .y = 2 }, .{ .x = 2, .y = 0 });
    const origin: Vec2 = .{ .x = 1, .y = 0.3 };
    const d = e.signedDistance(origin);
    var best: f64 = std.math.floatMax(f64);
    var i: usize = 0;
    while (i <= 10000) : (i += 1) {
        const t = @as(f64, @floatFromInt(i)) / 10000.0;
        best = @min(best, e.point(t).sub(origin).length());
    }
    try std.testing.expectApproxEqAbs(best, @abs(d.distance.distance), 1e-4);
}
