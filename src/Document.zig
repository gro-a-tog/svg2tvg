//! An SVG document read into a tree of its elements, and what its outermost
//! `svg` element says about its size: the natural size an image has before
//! anything draws it, and the `viewBox` in effect, which a fragment of the
//! URL that named the image may replace.
//!
//! Modelled on `Parsed` and `parseFromSlice` of std/json/static.zig: `parse`
//! returns a value that owns an arena, and `deinit` frees all of it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml");

const Length = @import("Length.zig");
const Transform = @import("Transform.zig");
pub const ViewBox = Transform.ViewBox;
pub const AspectRatio = Transform.AspectRatio;

const Document = @This();

arena: *std.heap.ArenaAllocator,
/// The outermost `svg` element.
root: Element,

pub const svg_namespace = "http://www.w3.org/2000/svg";
pub const xlink_namespace = "http://www.w3.org/1999/xlink";

const log = std.log.scoped(.svg2tvg);

pub const Element = struct {
    /// The name without its prefix. The tree holds the elements of the SVG
    /// namespace and of no namespace, and no other.
    name: []const u8,
    attributes: []const Attribute,
    children: []const Element,

    pub const Attribute = struct {
        /// The name of an attribute in no namespace, or `xlink:` and the
        /// name of one in the XLink namespace. The tree holds no other.
        name: []const u8,
        value: []const u8,
    };

    /// The value of the attribute `name`, or null when the element has
    /// none.
    pub fn get(element: Element, name: []const u8) ?[]const u8 {
        for (element.attributes) |attribute| {
            if (std.mem.eql(u8, attribute.name, name)) return attribute.value;
        }
        return null;
    }

    /// What the element refers to: its `href`, or its `xlink:href` when it
    /// has no `href`, as SVG 2 §16.1.4 orders them.
    pub fn href(element: Element) ?[]const u8 {
        return element.get("href") orelse element.get("xlink:href");
    }

    /// The length the attribute `name` holds. Null when the element has no
    /// such attribute, and when its value is no length or is below zero and
    /// `allows_negative` is false, since such a value counts as not given.
    pub fn length(element: Element, name: []const u8, allows_negative: bool) ?Length {
        const text = element.get(name) orelse return null;
        const result = Length.parse(text) catch return null;
        if (!allows_negative and result.value < 0) return null;
        return result;
    }

    /// The `viewBox` of the element. Null when it has none, and when its
    /// value is not four numbers or holds a width or a height below zero,
    /// which SVG 2 §8.6 makes an error that voids the attribute.
    pub fn viewBox(element: Element) ?ViewBox {
        return parseViewBox(element.get("viewBox") orelse return null) catch null;
    }

    /// The `preserveAspectRatio` of the element, or null when it has none
    /// that reads.
    pub fn aspectRatio(element: Element) ?AspectRatio {
        return AspectRatio.parse(element.get("preserveAspectRatio") orelse return null) catch null;
    }
};

/// The numbers of a list that white space, commas or both separate, as in
/// `viewBox` and `points`. A number may also follow another with only its
/// sign between them.
pub const NumberIterator = struct {
    text: []const u8,
    index: usize = 0,

    pub const Error = error{
        /// The list holds something that is no number.
        InvalidNumber,
    };

    /// The first character past the separators, or null at the end.
    pub fn peek(it: *NumberIterator) ?u8 {
        while (it.index < it.text.len and (std.ascii.isWhitespace(it.text[it.index]) or it.text[it.index] == ',')) it.index += 1;
        return if (it.index == it.text.len) null else it.text[it.index];
    }

    pub fn next(it: *NumberIterator) Error!?f32 {
        if (it.peek() == null) return null;
        const len = Length.numberLen(it.text[it.index..]);
        if (len == 0) return error.InvalidNumber;
        const value = std.fmt.parseFloat(f32, it.text[it.index..][0..len]) catch return error.InvalidNumber;
        it.index += len;
        return value;
    }
};

pub const ViewBoxError = error{
    /// The value is not four numbers, or its width or height is below zero.
    InvalidViewBox,
};

/// Reads the four numbers of a `viewBox`.
pub fn parseViewBox(text: []const u8) ViewBoxError!ViewBox {
    var numbers: NumberIterator = .{ .text = text };
    var values: [4]f32 = undefined;
    for (&values) |*value| {
        value.* = (numbers.next() catch return error.InvalidViewBox) orelse return error.InvalidViewBox;
        if (!std.math.isFinite(value.*)) return error.InvalidViewBox;
    }
    if ((numbers.next() catch return error.InvalidViewBox) != null) return error.InvalidViewBox;
    if (values[2] < 0 or values[3] < 0) return error.InvalidViewBox;
    return .{ .x = values[0], .y = values[1], .width = values[2], .height = values[3] };
}

pub const ParseOptions = struct {
    /// How deep the elements of the document may nest.
    max_nesting: usize = 256,
};

pub const ParseError = error{
    /// The bytes are not well-formed XML. The place is logged.
    MalformedXml,
    /// The document holds no `svg` element.
    NoSvgElement,
    /// The elements nest deeper than `ParseOptions.max_nesting`.
    NestingTooDeep,
} || Allocator.Error;

/// Reads `svg_bytes`, which the document does not keep. Free the result
/// with `deinit`.
pub fn parse(gpa: Allocator, svg_bytes: []const u8, options: ParseOptions) ParseError!Document {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = .init(gpa);
    errdefer arena.deinit();

    var static: xml.Reader.Static = .init(gpa, svg_bytes, .{});
    defer static.deinit();
    const reader = &static.interface;

    const top = while (true) {
        switch (try read(reader)) {
            .element_start => break try readElement(reader, arena.allocator(), options.max_nesting),
            .eof => return error.NoSvgElement,
            else => {},
        }
    };
    const root = findNamed(&top, "svg") orelse return error.NoSvgElement;
    return .{ .arena = arena, .root = root.* };
}

pub fn deinit(document: *Document) void {
    const gpa = document.arena.child_allocator;
    document.arena.deinit();
    gpa.destroy(document.arena);
    document.* = undefined;
}

fn read(reader: *xml.Reader) ParseError!xml.Reader.Node {
    return reader.read() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedXml, error.ReadFailed => {
            const location = reader.errorLocation();
            log.err("{d}:{d}: {t}", .{ location.line, location.column, reader.errorCode() });
            return error.MalformedXml;
        },
    };
}

/// Reads the element whose start tag the reader is at, with all it holds.
fn readElement(reader: *xml.Reader, arena: Allocator, nesting_left: usize) ParseError!Element {
    if (nesting_left == 0) return error.NestingTooDeep;
    var attributes: std.ArrayList(Element.Attribute) = .empty;
    for (0..reader.attributeCount()) |i| {
        const name = reader.attributeNameNs(i);
        // An attribute with no prefix is in no namespace (Namespaces in
        // XML 1.0 §6.2), though the reader gives it the element's default
        // one. A declaration of a namespace is no attribute of SVG.
        const kept = if (name.prefix.len == 0)
            if (std.mem.eql(u8, name.local, "xmlns")) continue else try arena.dupe(u8, name.local)
        else if (std.mem.eql(u8, name.ns, xlink_namespace))
            try std.mem.concat(arena, u8, &.{ "xlink:", name.local })
        else
            continue;
        try attributes.append(arena, .{ .name = kept, .value = try arena.dupe(u8, try reader.attributeValue(i)) });
    }
    const name = try arena.dupe(u8, reader.elementNameNs().local);

    var children: std.ArrayList(Element) = .empty;
    while (true) {
        switch (try read(reader)) {
            .element_start => {
                const ns = reader.elementNameNs().ns;
                if (ns.len != 0 and !std.mem.eql(u8, ns, svg_namespace)) {
                    try skipElement(reader);
                    continue;
                }
                try children.append(arena, try readElement(reader, arena, nesting_left - 1));
            },
            .element_end, .eof => break,
            else => {},
        }
    }
    return .{ .name = name, .attributes = attributes.items, .children = children.items };
}

/// Reads past the element whose start tag the reader is at.
fn skipElement(reader: *xml.Reader) ParseError!void {
    var depth: usize = 1;
    while (depth > 0) {
        switch (try read(reader)) {
            .element_start => depth += 1,
            .element_end => depth -= 1,
            .eof => return,
            else => {},
        }
    }
}

fn findNamed(element: *const Element, name: []const u8) ?*const Element {
    if (std.mem.eql(u8, element.name, name)) return element;
    for (element.children) |*child| {
        if (findNamed(child, name)) |found| return found;
    }
    return null;
}

/// The element of the document whose `id` is `id`, the first in document
/// order.
pub fn find(document: *const Document, id: []const u8) ?*const Element {
    return findId(&document.root, id);
}

fn findId(element: *const Element, id: []const u8) ?*const Element {
    if (element.get("id")) |own| {
        if (std.mem.eql(u8, own, id)) return element;
    }
    for (element.children) |*child| {
        if (findId(child, id)) |found| return found;
    }
    return null;
}

/// How the document's user space maps into the viewport it is drawn in.
pub const View = struct {
    /// Null when the document has no `viewBox` in effect, so that a user
    /// unit is a unit of the viewport.
    view_box: ?ViewBox = null,
    aspect_ratio: AspectRatio = .{},
};

/// The view of the document that `fragment` names, which is the part of
/// the image's URL after its `#`, with every percent escape decoded. By SVG
/// 2 §16.3.2 "SVG fragment identifiers definitions", the name of a `view`
/// element puts that element's `viewBox` and `preserveAspectRatio` in place
/// of the root's, and so does each part of `svgView(viewBox(x,y,w,h))` and
/// `svgView(preserveAspectRatio(none))`, which `;` separates when both
/// stand. What the fragment leaves out stays the root's. A fragment that
/// names neither, null among them, gives the root's own view.
pub fn view(document: *const Document, fragment: ?[]const u8) View {
    var result: View = .{
        .view_box = document.root.viewBox(),
        .aspect_ratio = document.root.aspectRatio() orelse .{},
    };
    const name = fragment orelse return result;
    if (std.mem.startsWith(u8, name, "svgView(") and std.mem.endsWith(u8, name, ")")) {
        var parts = std.mem.tokenizeScalar(u8, name["svgView(".len .. name.len - 1], ';');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, &std.ascii.whitespace);
            if (!std.mem.endsWith(u8, trimmed, ")")) continue;
            const open = std.mem.indexOfScalar(u8, trimmed, '(') orelse continue;
            const argument = trimmed[open + 1 .. trimmed.len - 1];
            if (std.mem.eql(u8, trimmed[0..open], "viewBox")) {
                if (parseViewBox(argument)) |view_box| {
                    result.view_box = view_box;
                } else |_| {}
            } else if (std.mem.eql(u8, trimmed[0..open], "preserveAspectRatio")) {
                if (AspectRatio.parse(argument)) |aspect_ratio| {
                    result.aspect_ratio = aspect_ratio;
                } else |_| {}
            }
        }
        return result;
    }
    const target = document.find(name) orelse return result;
    if (!std.mem.eql(u8, target.name, "view")) return result;
    if (target.viewBox()) |view_box| result.view_box = view_box;
    if (target.aspectRatio()) |aspect_ratio| result.aspect_ratio = aspect_ratio;
    return result;
}

/// The natural size of an image, in CSS pixels, each part of which the
/// image has or lacks by itself, as css-images-3 §4.1 "Object-Sizing
/// Terminology" defines them.
pub const NaturalSize = struct {
    width: ?f32 = null,
    height: ?f32 = null,
    /// The width over the height. Never zero and never infinite.
    ratio: ?f32 = null,
};

/// The natural size of the document as an image, by SVG 2 §8.12 "Intrinsic
/// sizing properties of SVG content". It has a width only when the root's
/// `width` is a length that is no percentage, and a height likewise. Its
/// ratio is that of the two when it has both, and else that of the
/// `viewBox` in effect, which `fragment` may change as `view` says. A ratio
/// with a part of zero is no ratio, as css-images-3 §4.1 has it.
pub fn naturalSize(document: *const Document, fragment: ?[]const u8) NaturalSize {
    var result: NaturalSize = .{
        .width = naturalLength(document.root, "width"),
        .height = naturalLength(document.root, "height"),
    };
    const ratio: ?f32 = if (result.width != null and result.height != null)
        result.width.? / result.height.?
    else if (document.view(fragment).view_box) |view_box|
        view_box.width / view_box.height
    else
        null;
    if (ratio) |r| {
        if (std.math.isFinite(r) and r > 0) result.ratio = r;
    }
    return result;
}

fn naturalLength(root: Element, name: []const u8) ?f32 {
    const length = root.length(name, false) orelse return null;
    if (length.isPercentage()) return null;
    return length.resolve(0);
}

const testing = std.testing;

fn expectNaturalSize(expected: NaturalSize, svg: []const u8, fragment: ?[]const u8) !void {
    var document = try parse(testing.allocator, svg, .{});
    defer document.deinit();
    try testing.expectEqual(expected, document.naturalSize(fragment));
}

test "the natural size has each part that the root gives" {
    // Both lengths: all three.
    try expectNaturalSize(.{ .width = 8, .height = 32, .ratio = 0.25 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" height="32px"/>
    , null);
    // A unit is kept: 1in is 96px, and 8mm is 8 * 96 / 25.4.
    try expectNaturalSize(.{ .width = 96, .height = 48, .ratio = 2 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="1in" height="36pt"/>
    , null);
    // One length and no viewBox: that length alone.
    try expectNaturalSize(.{ .width = 8 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8"/>
    , null);
    // One length and a viewBox: the ratio is the box's.
    try expectNaturalSize(.{ .height = 32, .ratio = 0.0625 },
        \\<svg xmlns="http://www.w3.org/2000/svg" height="32px" viewBox="0 0 4 64"/>
    , null);
    // Both lengths and a viewBox: the ratio is the lengths'.
    try expectNaturalSize(.{ .width = 8, .height = 32, .ratio = 0.25 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" height="32px" viewBox="0 0 4 64"/>
    , null);
    // Nothing: nothing.
    try expectNaturalSize(.{},
        \\<svg xmlns="http://www.w3.org/2000/svg"/>
    , null);
}

test "a percentage gives no natural length" {
    try expectNaturalSize(.{},
        \\<svg xmlns="http://www.w3.org/2000/svg" width="25%" height="50%"/>
    , null);
    try expectNaturalSize(.{ .height = 32 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="50%" height="32px"/>
    , null);
    try expectNaturalSize(.{ .ratio = 0.0625 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="25%" height="50%" viewBox="0,0,4,64"/>
    , null);
}

test "a ratio with a part of zero is no ratio" {
    try expectNaturalSize(.{ .width = 8 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" viewBox="0 0 8 0"/>
    , null);
    try expectNaturalSize(.{ .width = 8 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="8px" viewBox="0 0 0 8"/>
    , null);
    try expectNaturalSize(.{ .width = 0, .height = 8 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="0" height="8"/>
    , null);
}

test "a length that does not read counts as not given" {
    try expectNaturalSize(.{ .height = 5 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="wide" height="5"/>
    , null);
    try expectNaturalSize(.{ .height = 5 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="-3" height="5"/>
    , null);
    try expectNaturalSize(.{ .width = 5 },
        \\<svg xmlns="http://www.w3.org/2000/svg" width="5" viewBox="0 0 -4 4"/>
    , null);
}

const sprite =
    \\<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10" preserveAspectRatio="none">
    \\  <view id="wide" viewBox="0 0 16 8"/>
    \\  <view id="kept" preserveAspectRatio="xMinYMin slice"/>
    \\  <rect id="shape" width="1" height="1"/>
    \\</svg>
;

test "a fragment that names a view puts its viewBox in place of the root's" {
    var document = try parse(testing.allocator, sprite, .{});
    defer document.deinit();

    try testing.expectEqual(View{
        .view_box = .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .aspect_ratio = .{ .alignment = .none },
    }, document.view(null));
    try testing.expectEqual(1, document.naturalSize(null).ratio);

    // The view gives a viewBox and leaves the root's preserveAspectRatio.
    try testing.expectEqual(View{
        .view_box = .{ .x = 0, .y = 0, .width = 16, .height = 8 },
        .aspect_ratio = .{ .alignment = .none },
    }, document.view("wide"));
    try testing.expectEqual(2, document.naturalSize("wide").ratio);

    // The other way round.
    try testing.expectEqual(View{
        .view_box = .{ .x = 0, .y = 0, .width = 10, .height = 10 },
        .aspect_ratio = .{ .alignment = .x_min_y_min, .fit = .slice },
    }, document.view("kept"));

    // An element that is no view, and a name of nothing, change nothing.
    try testing.expectEqual(document.view(null), document.view("shape"));
    try testing.expectEqual(document.view(null), document.view("absent"));
}

test "a fragment of svgView gives a view of its own" {
    var document = try parse(testing.allocator, sprite, .{});
    defer document.deinit();

    try testing.expectEqual(View{
        .view_box = .{ .x = 1, .y = 2, .width = 30, .height = 10 },
        .aspect_ratio = .{ .alignment = .none },
    }, document.view("svgView(viewBox(1,2,30,10))"));
    try testing.expectEqual(3, document.naturalSize("svgView(viewBox(1,2,30,10))").ratio);
    try testing.expectEqual(View{
        .view_box = .{ .x = 0, .y = 0, .width = 4, .height = 2 },
        .aspect_ratio = .{ .alignment = .x_max_y_max, .fit = .meet },
    }, document.view("svgView(viewBox(0 0 4 2);preserveAspectRatio(xMaxYMax meet))"));
    // A viewBox that does not read leaves the root's.
    try testing.expectEqual(document.view(null), document.view("svgView(viewBox(1,2,3))"));
}

test "the tree holds the elements of SVG and their own attributes" {
    var document = try parse(testing.allocator,
        \\<?xml version="1.0"?>
        \\<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
        \\     xmlns:editor="http://example.org/editor" editor:width="99" width="4">
        \\  <editor:guides><rect width="5"/></editor:guides>
        \\  <g><use xlink:href="#a"/><use href="#b" xlink:href="#a"/></g>
        \\</svg>
    , .{});
    defer document.deinit();

    try testing.expectEqualStrings("svg", document.root.name);
    try testing.expectEqualStrings("4", document.root.get("width").?);
    try testing.expectEqual(1, document.root.children.len);
    const g = document.root.children[0];
    try testing.expectEqualStrings("g", g.name);
    try testing.expectEqualStrings("#a", g.children[0].href().?);
    try testing.expectEqualStrings("#b", g.children[1].href().?);
}

test "what is no SVG document is refused" {
    try testing.expectError(error.NoSvgElement, parse(testing.allocator, "<html><body/></html>", .{}));
    try testing.expectError(error.NestingTooDeep, parse(testing.allocator, "<svg><g><g><g/></g></g></svg>", .{ .max_nesting = 3 }));
    var document = try parse(testing.allocator, "<svg><g><g><g/></g></g></svg>", .{ .max_nesting = 4 });
    document.deinit();
}

test "a list of numbers reads with any of its separators" {
    var numbers: NumberIterator = .{ .text = " 20,6.5\n9.5 17 , 4-11.5 " };
    const expected = [_]f32{ 20, 6.5, 9.5, 17, 4, -11.5 };
    for (expected) |value| try testing.expectEqual(value, (try numbers.next()).?);
    try testing.expectEqual(null, try numbers.next());
    var bad: NumberIterator = .{ .text = "1 two" };
    try testing.expectEqual(1, (try bad.next()).?);
    try testing.expectError(error.InvalidNumber, bad.next());
}
