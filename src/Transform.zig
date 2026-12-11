//! The map from the user space of an SVG element to the space its picture is
//! written in: per axis, an origin taken off, a scale, and an offset added.
//! The converter reads no `transform` attribute, so a map never turns or
//! skews, and a `viewBox` in a viewport is all that makes one.
//!
//! Modelled on std/SemanticVersion.zig for its shape: a file that is a small
//! value type, with a `parse` that returns a named error and its tests
//! below. `fit` follows the steps of SVG 2 §8.2 "Computing the equivalent
//! transform of an SVG viewport".

const std = @import("std");
const tvg = @import("tinyvg/tinyvg.zig");
const Point = tvg.Point;

const Transform = @This();

origin_x: f32 = 0,
origin_y: f32 = 0,
scale_x: f32 = 1,
scale_y: f32 = 1,
offset_x: f32 = 0,
offset_y: f32 = 0,

pub const identity: Transform = .{};

/// The largest coordinate a point is mapped to. A TinyVG unit of 32 bits
/// with 12 of them for the fraction holds a little more.
pub const limit = 500_000;

/// A `viewBox` attribute: the rectangle of user space that fills a viewport.
pub const ViewBox = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    /// Whether the box has an area. SVG 2 §8.6 "The 'viewBox' attribute"
    /// has a width or a height of zero disable the rendering of the element.
    pub fn hasArea(view_box: ViewBox) bool {
        return view_box.width > 0 and view_box.height > 0;
    }
};

/// A `preserveAspectRatio` attribute, as SVG 2 §8.7 "The
/// 'preserveAspectRatio' attribute" reads it.
pub const AspectRatio = struct {
    alignment: Alignment = .x_mid_y_mid,
    fit: Fit = .meet,

    pub const Alignment = enum {
        /// Each axis scales by itself, so that the box fills the viewport.
        none,
        x_min_y_min,
        x_mid_y_min,
        x_max_y_min,
        x_min_y_mid,
        x_mid_y_mid,
        x_max_y_mid,
        x_min_y_max,
        x_mid_y_max,
        x_max_y_max,

        /// How much of the room left over on an axis goes before the box:
        /// none of it, half or all.
        fn share(alignment: Alignment) struct { x: f32, y: f32 } {
            return switch (alignment) {
                .none, .x_min_y_min => .{ .x = 0, .y = 0 },
                .x_mid_y_min => .{ .x = 0.5, .y = 0 },
                .x_max_y_min => .{ .x = 1, .y = 0 },
                .x_min_y_mid => .{ .x = 0, .y = 0.5 },
                .x_mid_y_mid => .{ .x = 0.5, .y = 0.5 },
                .x_max_y_mid => .{ .x = 1, .y = 0.5 },
                .x_min_y_max => .{ .x = 0, .y = 1 },
                .x_mid_y_max => .{ .x = 0.5, .y = 1 },
                .x_max_y_max => .{ .x = 1, .y = 1 },
            };
        }
    };

    pub const Fit = enum {
        /// The whole box shows, as large as the viewport lets it.
        meet,
        /// The box covers the whole viewport, as small as that lets it.
        slice,
    };

    pub const ParseError = error{
        /// The text names no alignment, or more than an alignment and a fit.
        InvalidAspectRatio,
    };

    /// Reads `<align> <meetOrSlice>?`.
    pub fn parse(text: []const u8) ParseError!AspectRatio {
        var words = std.mem.tokenizeAny(u8, text, &std.ascii.whitespace);
        const names = [_]struct { []const u8, Alignment }{
            .{ "none", .none },
            .{ "xMinYMin", .x_min_y_min },
            .{ "xMidYMin", .x_mid_y_min },
            .{ "xMaxYMin", .x_max_y_min },
            .{ "xMinYMid", .x_min_y_mid },
            .{ "xMidYMid", .x_mid_y_mid },
            .{ "xMaxYMid", .x_max_y_mid },
            .{ "xMinYMax", .x_min_y_max },
            .{ "xMidYMax", .x_mid_y_max },
            .{ "xMaxYMax", .x_max_y_max },
        };
        const first = words.next() orelse return error.InvalidAspectRatio;
        var result: AspectRatio = for (names) |name| {
            if (std.mem.eql(u8, first, name[0])) break .{ .alignment = name[1] };
        } else return error.InvalidAspectRatio;
        if (words.next()) |second| {
            if (std.mem.eql(u8, second, "meet")) {
                result.fit = .meet;
            } else if (std.mem.eql(u8, second, "slice")) {
                result.fit = .slice;
            } else return error.InvalidAspectRatio;
        }
        if (words.next() != null) return error.InvalidAspectRatio;
        return result;
    }
};

/// The map that puts `view_box` into the rectangle at `x`, `y` of `width`
/// by `height`, by the steps of SVG 2 §8.2. The box must have an area.
pub fn fit(view_box: ViewBox, aspect_ratio: AspectRatio, x: f32, y: f32, width: f32, height: f32) Transform {
    std.debug.assert(view_box.hasArea());
    var scale_x = width / view_box.width;
    var scale_y = height / view_box.height;
    if (aspect_ratio.alignment != .none) {
        const scale = switch (aspect_ratio.fit) {
            .meet => @min(scale_x, scale_y),
            .slice => @max(scale_x, scale_y),
        };
        scale_x = scale;
        scale_y = scale;
    }
    const share = aspect_ratio.alignment.share();
    return .{
        .origin_x = view_box.x,
        .origin_y = view_box.y,
        .scale_x = scale_x,
        .scale_y = scale_y,
        .offset_x = x + (width - view_box.width * scale_x) * share.x,
        .offset_y = y + (height - view_box.height * scale_y) * share.y,
    };
}

/// The map that moves by `x` and `y`.
pub fn translation(x: f32, y: f32) Transform {
    return .{ .offset_x = x, .offset_y = y };
}

/// The map that does `inner` and then `outer`.
pub fn then(inner: Transform, outer: Transform) Transform {
    return .{
        .origin_x = inner.origin_x,
        .origin_y = inner.origin_y,
        .scale_x = inner.scale_x * outer.scale_x,
        .scale_y = inner.scale_y * outer.scale_y,
        .offset_x = (inner.offset_x - outer.origin_x) * outer.scale_x + outer.offset_x,
        .offset_y = (inner.offset_y - outer.origin_y) * outer.scale_y + outer.offset_y,
    };
}

/// Where the map puts a point. A coordinate past `limit` stops there, and
/// one that is no number is zero, so that every result fits a TinyVG unit.
pub fn apply(transform: Transform, point: Point) Point {
    return .{
        .x = bound((point.x - transform.origin_x) * transform.scale_x + transform.offset_x),
        .y = bound((point.y - transform.origin_y) * transform.scale_y + transform.offset_y),
    };
}

fn bound(value: f32) f32 {
    if (std.math.isNan(value)) return 0;
    return std.math.clamp(value, -limit, limit);
}

/// Whether the map scales both axes alike, so that a circle stays one.
pub fn isUniform(transform: Transform) bool {
    return transform.scale_x == transform.scale_y;
}

/// A length that lies along no axis, such as the width of a stroke, after
/// the map. Where the axes scale apart, no one length is right, and this is
/// the one that keeps the area of a square.
pub fn length(transform: Transform, value: f32) f32 {
    if (transform.isUniform()) return bound(value * transform.scale_x);
    return bound(value * @sqrt(@abs(transform.scale_x * transform.scale_y)));
}

/// The radii of an ellipse and the turn of its x axis, in degrees.
pub const Ellipse = struct {
    radius_x: f32,
    radius_y: f32,
    rotation: f32,
};

/// The ellipse that the map makes of one. Where the axes scale apart, an
/// ellipse that is turned comes out with other radii and another turn,
/// which are the singular values of the matrix that draws it from the unit
/// circle and the turn of that matrix's first axis.
pub fn ellipse(transform: Transform, from: Ellipse) Ellipse {
    const sx = transform.scale_x;
    const sy = transform.scale_y;
    if (transform.isUniform()) return .{
        .radius_x = bound(from.radius_x * sx),
        .radius_y = bound(from.radius_y * sx),
        .rotation = from.rotation,
    };
    if (from.rotation == 0 or from.radius_x == from.radius_y) return .{
        .radius_x = bound(from.radius_x * sx),
        .radius_y = bound(from.radius_y * sy),
        .rotation = 0,
    };
    const phi = std.math.degreesToRadians(from.rotation);
    const a = sx * @cos(phi) * from.radius_x;
    const b = -sx * @sin(phi) * from.radius_y;
    const c = sy * @sin(phi) * from.radius_x;
    const d = sy * @cos(phi) * from.radius_y;
    const e = (a + d) / 2;
    const f = (a - d) / 2;
    const g = (c + b) / 2;
    const h = (c - b) / 2;
    const q = std.math.hypot(e, h);
    const r = std.math.hypot(f, g);
    const turn = (std.math.atan2(g, f) + std.math.atan2(h, e)) / 2;
    return .{
        .radius_x = bound(q + r),
        .radius_y = bound(@abs(q - r)),
        .rotation = std.math.radiansToDegrees(turn),
    };
}

const testing = std.testing;

test "a box of the viewport's shape maps without an offset" {
    const map = fit(.{ .x = 0, .y = 0, .width = 24, .height = 24 }, .{}, 0, 0, 48, 48);
    try testing.expectEqual(Point{ .x = 24, .y = 48 }, map.apply(.{ .x = 12, .y = 24 }));
}

test "none stretches the box over the viewport" {
    const map = fit(.{ .x = 0, .y = 0, .width = 4, .height = 64 }, .{ .alignment = .none }, 0, 0, 100, 700);
    try testing.expectEqual(Point{ .x = 100, .y = 350 }, map.apply(.{ .x = 4, .y = 32 }));
    try testing.expect(!map.isUniform());
}

test "meet shows the whole box and each alignment places it" {
    const box: ViewBox = .{ .x = 10, .y = 20, .width = 10, .height = 10 };
    // A wide viewport: the box is 100 wide in 300, so 200 are left over.
    const mid = fit(box, .{}, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 100, .y = 0 }, mid.apply(.{ .x = 10, .y = 20 }));
    try testing.expectEqual(Point{ .x = 200, .y = 100 }, mid.apply(.{ .x = 20, .y = 30 }));
    const min = fit(box, .{ .alignment = .x_min_y_max }, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 0, .y = 0 }, min.apply(.{ .x = 10, .y = 20 }));
    const max = fit(box, .{ .alignment = .x_max_y_min }, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 200, .y = 0 }, max.apply(.{ .x = 10, .y = 20 }));
    // A tall viewport leaves room below.
    const tall = fit(box, .{ .alignment = .x_min_y_max }, 0, 0, 100, 300);
    try testing.expectEqual(Point{ .x = 0, .y = 200 }, tall.apply(.{ .x = 10, .y = 20 }));
    const tall_mid = fit(box, .{ .alignment = .x_max_y_mid }, 0, 0, 100, 300);
    try testing.expectEqual(Point{ .x = 0, .y = 100 }, tall_mid.apply(.{ .x = 10, .y = 20 }));
}

test "slice covers the viewport and each alignment places it" {
    const box: ViewBox = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    // The box is 300 tall over a viewport of 100, so 200 hang over.
    const mid = fit(box, .{ .fit = .slice }, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 0, .y = -100 }, mid.apply(.{ .x = 0, .y = 0 }));
    try testing.expectEqual(Point{ .x = 300, .y = 200 }, mid.apply(.{ .x = 10, .y = 10 }));
    const min = fit(box, .{ .alignment = .x_mid_y_min, .fit = .slice }, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 0, .y = 0 }, min.apply(.{ .x = 0, .y = 0 }));
    const max = fit(box, .{ .alignment = .x_mid_y_max, .fit = .slice }, 0, 0, 300, 100);
    try testing.expectEqual(Point{ .x = 0, .y = -200 }, max.apply(.{ .x = 0, .y = 0 }));
}

test "an aspect ratio reads each alignment and fit" {
    try testing.expectEqual(AspectRatio{ .alignment = .none }, try AspectRatio.parse("none"));
    try testing.expectEqual(AspectRatio{ .alignment = .none, .fit = .slice }, try AspectRatio.parse(" none  slice "));
    try testing.expectEqual(AspectRatio{ .alignment = .x_max_y_min, .fit = .meet }, try AspectRatio.parse("xMaxYMin meet"));
    try testing.expectEqual(AspectRatio{ .alignment = .x_min_y_mid, .fit = .slice }, try AspectRatio.parse("xMinYMid slice"));
    try testing.expectEqual(AspectRatio{}, try AspectRatio.parse("xMidYMid"));
    try testing.expectError(error.InvalidAspectRatio, AspectRatio.parse(""));
    try testing.expectError(error.InvalidAspectRatio, AspectRatio.parse("xmidymid"));
    try testing.expectError(error.InvalidAspectRatio, AspectRatio.parse("xMidYMid stretch"));
    try testing.expectError(error.InvalidAspectRatio, AspectRatio.parse("xMidYMid meet slice"));
}

test "a map after a map is both" {
    const inner = fit(.{ .x = 0, .y = 0, .width = 16, .height = 8 }, .{}, 0, 0, 16, 8).then(translation(2, 1));
    const outer = fit(.{ .x = 1, .y = 1, .width = 16, .height = 8 }, .{}, 0, 0, 160, 80);
    const both = inner.then(outer);
    try testing.expectEqual(outer.apply(inner.apply(.{ .x = 4, .y = 3 })), both.apply(.{ .x = 4, .y = 3 }));
    try testing.expectEqual(Point{ .x = 50, .y = 30 }, both.apply(.{ .x = 4, .y = 3 }));
}

test "a coordinate past the limit stops there" {
    const map = fit(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, .{ .alignment = .none }, 0, 0, 1000, 1000);
    try testing.expectEqual(Point{ .x = limit, .y = -limit }, map.apply(.{ .x = 1e30, .y = -1e30 }));
    try testing.expectEqual(Point{ .x = 0, .y = 0 }, map.apply(.{ .x = std.math.nan(f32), .y = 0 }));
}

test "an ellipse under a map that scales the axes apart" {
    const map = fit(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, .{ .alignment = .none }, 0, 0, 3, 1);
    // A circle becomes an ellipse along the axes.
    try testing.expectEqual(Ellipse{ .radius_x = 6, .radius_y = 2, .rotation = 0 }, map.ellipse(.{ .radius_x = 2, .radius_y = 2, .rotation = 30 }));
    // An ellipse on its side, 1 wide and 2 tall, becomes 3 wide and 2 tall:
    // its long axis is now the x axis.
    const turned = map.ellipse(.{ .radius_x = 2, .radius_y = 1, .rotation = 90 });
    try testing.expectApproxEqAbs(3, turned.radius_x, 1e-5);
    try testing.expectApproxEqAbs(2, turned.radius_y, 1e-5);
    try testing.expectApproxEqAbs(0, @sin(std.math.degreesToRadians(turned.rotation)), 1e-5);
    // A length along no axis keeps the area of a square.
    try testing.expectApproxEqAbs(@sqrt(3.0) * 2, map.length(2), 1e-5);
}
