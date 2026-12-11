//! Tests of the conversion, which read each TinyVG document back with the
//! parser and compare what it draws: for each command its kind, its color,
//! and the box around its points.
//!
//! Modelled on the tests of std/json/static_test.zig, which sit in a file
//! of their own beside the code they call.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const conversion = @import("conversion.zig");
const Diagnostics = conversion.Diagnostics;
const tvg = conversion.tvg;

/// One line for the size and one for each command: `fill` or `stroke` with
/// its width, the color as six digits, and the corners of the box around
/// the points of its path, each number rounded to a hundredth.
fn describe(gpa: Allocator, bytes: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;

    var reader: std.Io.Reader = .fixed(bytes);
    var parser = try tvg.parse(gpa, &reader);
    defer parser.deinit();
    try w.print("{d}x{d}\n", .{ parser.header.width, parser.header.height });
    while (try parser.next()) |command| {
        const path, const style = switch (command) {
            .fill_path => |data| .{ data.path, data.style },
            .draw_line_path => |data| path: {
                try w.print("stroke {d} ", .{hundredth(data.line_width)});
                break :path .{ data.path, data.style };
            },
            else => return error.UnexpectedCommand,
        };
        if (command == .fill_path) try w.writeAll("fill ");
        const color = parser.color_table[style.flat].toRgba8();
        try w.print("{x:0>2}{x:0>2}{x:0>2}", .{ color[0], color[1], color[2] });

        var min: tvg.Point = .{ .x = std.math.inf(f32), .y = std.math.inf(f32) };
        var max: tvg.Point = .{ .x = -std.math.inf(f32), .y = -std.math.inf(f32) };
        for (path.segments) |segment| {
            grow(&min, &max, segment.start);
            for (segment.commands) |node| switch (node) {
                .line => |n| grow(&min, &max, n.data),
                .bezier => |n| {
                    grow(&min, &max, n.data.c0);
                    grow(&min, &max, n.data.c1);
                    grow(&min, &max, n.data.p1);
                },
                .quadratic_bezier => |n| {
                    grow(&min, &max, n.data.c);
                    grow(&min, &max, n.data.p1);
                },
                .arc_circle => |n| grow(&min, &max, n.data.target),
                .arc_ellipse => |n| grow(&min, &max, n.data.target),
                .horiz, .vert, .close => {},
            };
        }
        try w.print(" {d},{d} {d},{d}\n", .{ hundredth(min.x), hundredth(min.y), hundredth(max.x), hundredth(max.y) });
    }
    return out.toOwnedSlice();
}

fn grow(min: *tvg.Point, max: *tvg.Point, point: tvg.Point) void {
    min.x = @min(min.x, point.x);
    min.y = @min(min.y, point.y);
    max.x = @max(max.x, point.x);
    max.y = @max(max.y, point.y);
}

fn hundredth(value: f32) f32 {
    return @round(value * 100) / 100;
}

/// Converts `svg` and compares what `describe` says of it. A conversion
/// that leaves something out fails the test, unless `options` takes it.
fn expectPicture(expected: []const u8, svg: []const u8, options: conversion) !void {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{ .arena = arena.allocator() };
    var with_diagnostics = options;
    if (options.diagnostics == null) with_diagnostics.diagnostics = &diagnostics;

    const bytes = try conversion.tvg_from_svg(gpa, svg, with_diagnostics);
    defer gpa.free(bytes);
    for (diagnostics.errors.items) |err| std.debug.print("{f}\n", .{err});
    try testing.expectEqual(0, diagnostics.errors.items.len);
    const actual = try describe(gpa, bytes);
    defer gpa.free(actual);
    try testing.expectEqualStrings(expected, actual);
}

/// The diagnostics of a conversion, one line for each.
fn expectDiagnostics(expected: []const u8, svg: []const u8) !void {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{ .arena = arena.allocator() };
    const bytes = try conversion.tvg_from_svg(gpa, svg, .{ .diagnostics = &diagnostics });
    defer gpa.free(bytes);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (diagnostics.errors.items) |err| try out.writer.print("{f}\n", .{err});
    try testing.expectEqualStrings(expected, out.written());
}

const viewport_tall: conversion.Viewport = .{ .width = 100, .height = 700 };

test "the call without options writes the bytes it wrote before" {
    // An icon of zui, `check.svg`, and the SHA-256 of what the converter
    // made of it at ba750dc, before it read lengths or took a viewport.
    const gpa = testing.allocator;
    const bytes = try conversion.tvg_from_svg(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="20 6.5 9.5 17 4 11.5"/></svg>
    , .{});
    defer gpa.free(bytes);
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    try testing.expectEqualSlices(u8, &legacy_check_digest, digest[0..8]);
}

const legacy_check_digest = [8]u8{ 0xd5, 0x42, 0x8c, 0x83, 0xd5, 0x88, 0xb7, 0x52 };

test "a percentage is read, of the viewport's width and of its height" {
    try expectPicture(
        \\100x700
        \\fill 00ff00 0,0 100,350
        \\fill 00ffff 0,350 100,700
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg">
        \\  <rect y="0" width="100%" height="50%" fill="lime"/>
        \\  <rect y="50%" width="100%" height="50%" fill="aqua"/>
        \\</svg>
    , .{ .viewport = viewport_tall });
}

test "a length keeps its unit on a shape and on a stroke" {
    // 1in is 96, 12pt is 16, 1em is 16, 25.4mm is 96, 1pc is 16.
    try expectPicture(
        \\200x200
        \\fill 000000 16,16 112,32
        \\stroke 16 000000 16,16 112,32
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">
        \\  <rect x="1em" y="12pt" width="25.4mm" height="16px" stroke="black" stroke-width="1pc"/>
        \\</svg>
    , .{});
}

test "a stroke that gives no width is 2 wide, unless the options say" {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20">
        \\  <path d="M2 2 L18 2" fill="none" stroke="black"/>
        \\</svg>
    ;
    try expectPicture(
        \\20x20
        \\stroke 2 000000 2,2 18,2
        \\
    , svg, .{});
    // SVG's own default.
    try expectPicture(
        \\20x20
        \\stroke 1 000000 2,2 18,2
        \\
    , svg, .{ .default_stroke_width = 1 });
}

test "the root's lengths keep their units" {
    try expectPicture(
        \\96x48
        \\fill 000000 0,0 48,48
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="36pt">
        \\  <rect width="50%" height="100%"/>
        \\</svg>
    , .{});
}

test "a percentage is taken of the viewBox where there is one" {
    // The box is 4 by 64 user units over a viewport of 100 by 700, so 50%
    // of its height is 32 units and 350 pixels.
    try expectPicture(
        \\100x700
        \\fill 00ff00 0,0 100,350
        \\fill 00ffff 0,350 100,700
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" height="32px" viewBox="0 0 4 64" preserveAspectRatio="none">
        \\  <rect y="0" width="100%" height="50%" fill="lime"/>
        \\  <rect y="50%" width="100%" height="50%" fill="aqua"/>
        \\</svg>
    , .{ .viewport = viewport_tall });
}

test "a length along no axis is a percentage of the diagonal" {
    // The viewport is 100 by 700, whose diagonal over the root of two is
    // 500, so a stroke of 10% is 50 wide: 25 to each side of x = 25.
    try expectPicture(
        \\100x700
        \\fill ff00ff 0,175 50,525
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg">
        \\  <line x1="25%" y1="25%" x2="25%" y2="75%" stroke="fuchsia" stroke-width="10%"/>
        \\</svg>
    , .{ .viewport = viewport_tall });
    // A circle's radius goes by the same rule: 10% of 500 is 50.
    try expectPicture(
        \\100x700
        \\fill 000000 0,350 100,350
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg"><circle cx="50%" cy="50%" r="10%"/></svg>
    , .{ .viewport = viewport_tall });
}

test "a document with no viewBox is drawn at its own size and stretched to the viewport" {
    // 100 by 700 over a viewport of 768 by 256: each x grows by 7.68 and
    // each y shrinks by 700 over 256.
    try expectPicture(
        \\768x256
        \\fill 00ff00 0,0 768,128
        \\fill ff00ff 0,64 384,192
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="100px" height="700px">
        \\  <rect y="0" width="100px" height="350px" fill="lime"/>
        \\  <rect y="175px" width="50px" height="350px" fill="fuchsia"/>
        \\</svg>
    , .{ .viewport = .{ .width = 768, .height = 256 } });
    // A side the root gives no length for is the viewport's, so only x
    // stretches here: 8 units are 768 pixels, and 128 units 128 pixels.
    try expectPicture(
        \\768x256
        \\fill 000000 0,0 384,128
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px"><rect width="4" height="128"/></svg>
    , .{ .viewport = .{ .width = 768, .height = 256 } });
    // A side of no length leaves nothing to draw.
    try expectPicture(
        \\768x256
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="0" height="8"><rect width="4" height="4"/></svg>
    , .{ .viewport = .{ .width = 768, .height = 256 } });
}

test "a viewport need not be whole" {
    try expectPicture(
        \\11x21
        \\fill 000000 0,0 5.25,20.25
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg"><rect width="50%" height="100%"/></svg>
    , .{ .viewport = .{ .width = 10.5, .height = 20.25 } });
}

test "a document with no size converts only for a viewport" {
    const svg =
        \\<svg xmlns="http://www.w3.org/2000/svg"><rect width="100%" height="100%"/></svg>
    ;
    try testing.expectError(error.NoWidthHeightDefined, conversion.tvg_from_svg(testing.allocator, svg, .{}));
    try testing.expectError(error.InvalidViewport, conversion.tvg_from_svg(testing.allocator, svg, .{ .viewport = .{ .width = 0, .height = 10 } }));
    try testing.expectError(error.InvalidViewport, conversion.tvg_from_svg(testing.allocator, svg, .{ .viewport = .{ .width = 10, .height = std.math.nan(f32) } }));
}

test "a document with one length and a ratio has a size of its own" {
    // 8 wide with a box of 4 by 64: 128 tall.
    try expectPicture(
        \\8x128
        \\fill 000000 0,0 8,64
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" viewBox="0 0 4 64"><rect width="100%" height="50%"/></svg>
    , .{});
    // A percentage on the root gives no length, so the box is the size.
    try expectPicture(
        \\24x24
        \\fill 000000 0,0 12,24
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="100%" height="100%" viewBox="0 0 24 24"><rect width="12" height="24"/></svg>
    , .{});
}

const box_in_wide =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10" preserveAspectRatio="{s}"><rect width="10" height="10"/></svg>
;

fn expectAspectRatio(expected: []const u8, comptime aspect_ratio: []const u8, viewport: conversion.Viewport) !void {
    try expectPicture(expected, std.fmt.comptimePrint(box_in_wide, .{aspect_ratio}), .{ .viewport = viewport });
}

test "preserveAspectRatio places the viewBox in the viewport" {
    const wide: conversion.Viewport = .{ .width = 300, .height = 100 };
    const tall: conversion.Viewport = .{ .width = 100, .height = 300 };
    try expectAspectRatio("300x100\nfill 000000 0,0 300,100\n", "none", wide);
    try expectAspectRatio("300x100\nfill 000000 100,0 200,100\n", "xMidYMid", wide);
    try expectAspectRatio("300x100\nfill 000000 100,0 200,100\n", "xMidYMid meet", wide);
    try expectAspectRatio("300x100\nfill 000000 0,0 100,100\n", "xMinYMid meet", wide);
    try expectAspectRatio("300x100\nfill 000000 200,0 300,100\n", "xMaxYMax meet", wide);
    try expectAspectRatio("100x300\nfill 000000 0,0 100,100\n", "xMidYMin meet", tall);
    try expectAspectRatio("100x300\nfill 000000 0,100 100,200\n", "xMinYMid meet", tall);
    try expectAspectRatio("100x300\nfill 000000 0,200 100,300\n", "xMaxYMax meet", tall);
    try expectAspectRatio("300x100\nfill 000000 0,-100 300,200\n", "xMidYMid slice", wide);
    try expectAspectRatio("300x100\nfill 000000 0,0 300,300\n", "xMidYMin slice", wide);
    try expectAspectRatio("300x100\nfill 000000 0,-200 300,100\n", "xMinYMax slice", wide);
    try expectAspectRatio("100x300\nfill 000000 -100,0 200,300\n", "xMidYMid slice", tall);
    try expectAspectRatio("100x300\nfill 000000 0,0 300,300\n", "xMinYMin slice", tall);
    try expectAspectRatio("100x300\nfill 000000 -200,0 100,300\n", "xMaxYMid slice", tall);
}

test "a viewBox with no preserveAspectRatio is fitted whole and centered" {
    try expectPicture(
        \\300x100
        \\fill 000000 100,0 200,100
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><rect width="10" height="10"/></svg>
    , .{ .viewport = .{ .width = 300, .height = 100 } });
}

test "a viewBox of no width or no height draws nothing" {
    try expectPicture(
        \\100x700
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" viewBox="0 0 8 0" preserveAspectRatio="none">
        \\  <rect y="0" width="100%" height="100%" fill="lime"/>
        \\</svg>
    , .{ .viewport = viewport_tall });
}

test "a radius and a stroke scale with the viewBox" {
    const gpa = testing.allocator;
    const bytes = try conversion.tvg_from_svg(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none" stroke="black" stroke-width="2">
        \\  <circle cx="12" cy="12" r="5"/>
        \\</svg>
    , .{});
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var parser = try tvg.parse(gpa, &reader);
    defer parser.deinit();
    const command = (try parser.next()).?;
    try testing.expectEqual(4, command.draw_line_path.line_width);
    const arc = command.draw_line_path.path.segments[0].commands[0].arc_circle;
    try testing.expectEqual(10, arc.data.radius);
    try testing.expectEqual(tvg.Point{ .x = 34, .y = 24 }, arc.data.target);
}

test "a circle under axes that scale apart is an ellipse" {
    const gpa = testing.allocator;
    const bytes = try conversion.tvg_from_svg(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10" preserveAspectRatio="none"><circle cx="5" cy="5" r="5"/></svg>
    , .{ .viewport = .{ .width = 300, .height = 100 } });
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var parser = try tvg.parse(gpa, &reader);
    defer parser.deinit();
    const arc = (try parser.next()).?.fill_path.path.segments[0].commands[0].arc_ellipse;
    try testing.expectEqual(150, arc.data.radius_x);
    try testing.expectEqual(50, arc.data.radius_y);
    try testing.expectEqual(tvg.Point{ .x = 300, .y = 50 }, arc.data.target);
}

test "the background of the root's style fills the viewport" {
    try expectPicture(
        \\100x100
        \\fill 008000 0,0 100,100
        \\
    ,
        \\<svg xmlns='http://www.w3.org/2000/svg' style='background: green'></svg>
    , .{ .viewport = .{ .width = 100, .height = 100 } });
    try expectPicture(
        \\30x20
        \\fill ff0000 0,0 30,20
        \\fill 000000 0,0 15,20
        \\
    ,
        \\<svg xmlns='http://www.w3.org/2000/svg' style='background-color: #f00;'><rect width="50%" height="100%"/></svg>
    , .{ .viewport = .{ .width = 30, .height = 20 } });
    try expectDiagnostics(
        \\dropped declaration: opacity in the style of svg
        \\invalid value: background="url(a.png)" of svg
        \\
    ,
        \\<svg xmlns='http://www.w3.org/2000/svg' width="1" height="1" style='opacity: 0.5; background: url(a.png)'></svg>
    );
}

const sprite =
    \\<svg xmlns="http://www.w3.org/2000/svg">
    \\  <symbol id="rect-shape" viewBox="0 0 16 8">
    \\    <rect width="16" height="8" fill="red"/>
    \\    <rect x="4" width="8" height="8" fill="green"/>
    \\  </symbol>
    \\  <use href="#rect-shape"/>
    \\  <view id="rect" viewBox="0 0 16 8"/>
    \\</svg>
;

test "a fragment that names a view draws with its viewBox" {
    // The view makes the document 16 by 8 user units, which a viewport of
    // 200 by 100 shows whole, and the symbol fills them.
    try expectPicture(
        \\200x100
        \\fill ff0000 0,0 200,100
        \\fill 008000 50,0 150,100
        \\
    , sprite, .{ .viewport = .{ .width = 200, .height = 100 }, .fragment = "rect" });
    // With the view, the document has a size of its own.
    try expectPicture(
        \\16x8
        \\fill ff0000 0,0 16,8
        \\fill 008000 4,0 12,8
        \\
    , sprite, .{ .fragment = "rect" });
    try testing.expectError(error.NoWidthHeightDefined, conversion.tvg_from_svg(testing.allocator, sprite, .{}));
    // Without it, the symbol is fitted whole into the viewport: 100 by 50,
    // centered in 100 by 100.
    try expectPicture(
        \\100x100
        \\fill ff0000 0,25 100,75
        \\fill 008000 25,25 75,75
        \\
    , sprite, .{ .viewport = .{ .width = 100, .height = 100 } });
}

test "a fragment of svgView draws with its viewBox" {
    try expectPicture(
        \\100x100
        \\fill 000000 0,0 100,100
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><rect x="10" y="10" width="20" height="20"/></svg>
    , .{ .viewport = .{ .width = 100, .height = 100 }, .fragment = "svgView(viewBox(10,10,20,20))" });
}

test "a use draws what it names, moved by its x and y" {
    try expectPicture(
        \\40x40
        \\fill 0000ff 0,0 10,10
        \\fill ff0000 20,30 30,40
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="40" height="40">
        \\  <defs><rect id="r" width="10" height="10"/></defs>
        \\  <use href="#r" fill="blue"/>
        \\  <g fill="red"><use xlink:href="#r" x="20" y="30"/></g>
        \\</svg>
    , .{});
    try expectDiagnostics(
        \\unresolved reference: #absent
        \\unresolved reference: other.svg#r
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><use href="#absent"/><use href="other.svg#r"/></svg>
    );
    try testing.expectError(error.NestingTooDeep, conversion.tvg_from_svg(testing.allocator,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><g id="g"><use href="#g"/></g></svg>
    , .{}));
}

test "a document that draws more elements than the limit is refused" {
    // Each group draws the one before it twice, so the last one draws over
    // a thousand elements of a document that holds 28.
    const doubling =
        \\<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"><defs>
        \\<rect id="a0" width="1" height="1"/>
        \\<g id="a1"><use href="#a0"/><use href="#a0"/></g>
        \\<g id="a2"><use href="#a1"/><use href="#a1"/></g>
        \\<g id="a3"><use href="#a2"/><use href="#a2"/></g>
        \\<g id="a4"><use href="#a3"/><use href="#a3"/></g>
        \\<g id="a5"><use href="#a4"/><use href="#a4"/></g>
        \\<g id="a6"><use href="#a5"/><use href="#a5"/></g>
        \\<g id="a7"><use href="#a6"/><use href="#a6"/></g>
        \\<g id="a8"><use href="#a7"/><use href="#a7"/></g>
        \\</defs><use href="#a8"/></svg>
    ;
    try testing.expectError(error.TooManyElements, conversion.tvg_from_svg(testing.allocator, doubling, .{ .max_elements = 1000 }));
    const tvg_bytes = try conversion.tvg_from_svg(testing.allocator, doubling, .{});
    testing.allocator.free(tvg_bytes);
}

test "a symbol takes the size its use gives it" {
    try expectPicture(
        \\100x100
        \\fill 000000 10,20 50,40
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
        \\  <symbol id="s" viewBox="0 0 2 1" preserveAspectRatio="none"><rect width="2" height="1"/></symbol>
        \\  <use href="#s" x="10" y="20" width="40" height="20"/>
        \\</svg>
    , .{});
}

test "each attribute the converter drops is said" {
    try expectDiagnostics(
        \\dropped attribute: transform of g
        \\dropped attribute: opacity of path
        \\dropped attribute: clip-path of path
        \\dropped attribute: mask of rect
        \\dropped attribute: style of rect
        \\dropped attribute: fill-opacity of circle
        \\unrecognized element: clipPath
        \\unrecognized element: text
        \\invalid value: fill="url(#gradient)" of rect
        \\invalid value: width="wide" of rect
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24">
        \\  <title>Nothing is lost with a title</title>
        \\  <g transform="rotate(45)">
        \\    <path d="M0 0h4" opacity="0.5" clip-path="url(#c)"/>
        \\    <rect width="4" height="4" mask="url(#m)" style="fill: red"/>
        \\    <circle r="2" fill-opacity=".5" opacity="1" transform=""/>
        \\  </g>
        \\  <clipPath id="c"><rect width="4" height="4"/></clipPath>
        \\  <text>words</text>
        \\  <rect width="wide" height="4" fill="url(#gradient)"/>
        \\</svg>
    );
}

test "what stands in defs or a clipPath is not drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{ .arena = arena.allocator() };
    try expectPicture(
        \\8x8
        \\fill 000000 0,0 4,4
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
        \\  <defs><rect width="8" height="8"/></defs>
        \\  <clipPath><rect width="8" height="8"/></clipPath>
        \\  <g display="none"><rect width="8" height="8"/></g>
        \\  <rect width="4" height="4"/>
        \\</svg>
    , .{ .diagnostics = &diagnostics });
    try testing.expectEqual(1, diagnostics.errors.items.len);
}

test "the sweep flag of an arc is written as TinyVG has it" {
    // SVG sets the flag for an arc towards growing angles, which turns
    // right where y grows downwards. TinyVG sets it for a turn to the left.
    const gpa = testing.allocator;
    const bytes = try conversion.tvg_from_svg(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" fill="none" stroke="black"><path d="M4 12A8 8 0 0 1 20 12A8 8 0 0 0 4 12"/></svg>
    , .{});
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var parser = try tvg.parse(gpa, &reader);
    defer parser.deinit();
    const commands = (try parser.next()).?.draw_line_path.path.segments[0].commands;
    try testing.expectEqual(false, commands[0].arc_ellipse.data.sweep);
    try testing.expectEqual(true, commands[1].arc_ellipse.data.sweep);
}

test "a line with a butt or a square cap is the rectangle its stroke fills" {
    // TinyVG draws every cap round, so the stroke is written as its area.
    try expectPicture(
        \\20x20
        \\fill 000000 2,8 18,12
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><line x1="2" y1="10" x2="18" y2="10" stroke="black" stroke-width="4"/></svg>
    , .{});
    try expectPicture(
        \\20x20
        \\fill 000000 0,8 20,12
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" stroke-linecap="square"><line x1="2" y1="10" x2="18" y2="10" stroke="black" stroke-width="4"/></svg>
    , .{});
    // A round cap is what TinyVG draws, so the line stays a stroke.
    try expectPicture(
        \\20x20
        \\stroke 4 000000 2,10 18,10
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" fill="none" stroke-linecap="round"><line x1="2" y1="10" x2="18" y2="10" stroke="black" stroke-width="4"/></svg>
    , .{});
}

test "currentColor is the color attribute, or the default color" {
    try expectPicture(
        \\8x8
        \\fill ff0000 0,0 4,4
        \\fill 0000ff 4,4 8,8
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8" fill="none" color="red">
        \\  <rect width="4" height="4" fill="currentColor"/>
        \\  <rect x="4" y="4" width="4" height="4" color="blue" fill="currentcolor"/>
        \\</svg>
    , .{});
}

test "a shape with no size draws nothing and is no error" {
    try expectPicture(
        \\8x8
        \\
    ,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8">
        \\  <rect width="4"/><circle cx="4" cy="4"/><ellipse rx="0" ry="3"/><polygon points=""/><path/>
        \\</svg>
    , .{});
}

test "a rect's radius that is not given is the other one, and at most half a side" {
    const gpa = testing.allocator;
    const bytes = try conversion.tvg_from_svg(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="10" rx="8"/></svg>
    , .{});
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var parser = try tvg.parse(gpa, &reader);
    defer parser.deinit();
    const segment = (try parser.next()).?.fill_path.path.segments[0];
    try testing.expectEqual(tvg.Point{ .x = 8, .y = 0 }, segment.start);
    const arc = segment.commands[1].arc_ellipse;
    try testing.expectEqual(8, arc.data.radius_x);
    try testing.expectEqual(5, arc.data.radius_y);
    try testing.expectEqual(tvg.Point{ .x = 20, .y = 5 }, arc.data.target);
}

test "a document is read once for its size and for each picture" {
    const gpa = testing.allocator;
    var document = try conversion.Document.parse(gpa,
        \\<svg xmlns="http://www.w3.org/2000/svg" height="32px" viewBox="0 0 4 64" preserveAspectRatio="none">
        \\  <rect width="100%" height="50%"/>
        \\</svg>
    , .{});
    defer document.deinit();
    try testing.expectEqual(conversion.Document.NaturalSize{ .height = 32, .ratio = 0.0625 }, document.naturalSize(null));
    inline for (.{ .{ 2, 32, "2x32\nfill 000000 0,0 2,16\n" }, .{ 100, 50, "100x50\nfill 000000 0,0 100,25\n" } }) |case| {
        const bytes = try conversion.convert(gpa, &document, .{ .viewport = .{ .width = case[0], .height = case[1] } });
        defer gpa.free(bytes);
        const actual = try describe(gpa, bytes);
        defer gpa.free(actual);
        try testing.expectEqualStrings(case[2], actual);
    }
}

test "a conversion frees what it allocates when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, convertAndFree, .{sprite});
}

fn convertAndFree(gpa: Allocator, svg: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{ .arena = arena.allocator() };
    const bytes = try conversion.tvg_from_svg(gpa, svg, .{
        .viewport = .{ .width = 100, .height = 100 },
        .fragment = "rect",
        .diagnostics = &diagnostics,
    });
    gpa.free(bytes);
}
