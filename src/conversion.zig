//! The conversion of an SVG document to TinyVG, and its options, which are
//! the fields of this file.
//!
//! A TinyVG document has one size, so the converter draws for one viewport:
//! the one `viewport` gives, or the size the document has by itself. It
//! resolves each percentage against that viewport or the `viewBox` in it
//! (SVG 2 §8.9 "Units"), and writes every coordinate in units of the
//! viewport, so that one unit of the result is one CSS pixel of it.
//!
//! What TinyVG cannot hold, the converter leaves out, and says so in
//! `diagnostics`: see `Diagnostics.Error`. Four things it changes without
//! a word, since nothing can be said per element:
//!
//! - TinyVG has no line caps and no line joins, and its readers draw both
//!   round. A `line` whose cap is not round is written as the filled
//!   rectangle that its stroke covers. Every other stroke comes out round.
//! - A stroke has one width, so where `preserveAspectRatio="none"` scales
//!   the axes apart, a stroke is as wide as keeps the area of a square.
//! - TinyVG fills by the even-odd rule, as `rendering.zig` of its SDK
//!   does, and SVG by nonzero unless `fill-rule` says. A path that crosses
//!   itself can come out with a hole.
//! - `em` is 16 pixels and `ex` is 8, since no `font-size` is read.
//!
//! The options are the fields of this file, as they were upstream, so that
//! `tvg_from_svg(gpa, bytes, .{})` reads as before. `convert` is modelled on
//! `parseFromTokenSourceLeaky` of std/json/static.zig, which makes a value
//! from a source that is already open, and `ConvertError` on its
//! `ParseError`, a set with a name for each failure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ut = @import("util.zig");
const ColorHash = ut.ColorHash;
const NodeMaker = ut.NodeMaker;
const ColMap = ut.ColMap;
const svg_ut = @import("svg-util.zig");
const SvgColor = svg_ut.SvgColor;

pub const Document = @import("Document.zig");
pub const Diagnostics = @import("Diagnostics.zig");
pub const Length = @import("Length.zig");
pub const Transform = @import("Transform.zig");

pub const tvg = @import("tinyvg/tinyvg.zig");
pub const Color = tvg.Color;
const Segment = tvg.Path.Segment;
const Node = tvg.Path.Node;
const Point = tvg.Point;

const Options = @This();

/// How deep the elements of the document may nest, each `use` on the way
/// counted with what it refers to.
xml_max_nesting: usize = 256,
/// How many elements the converter may draw, each one that a `use` refers
/// to counted every time it is drawn. A document of a kilobyte whose `use`
/// elements each draw two more asks for millions of shapes.
max_elements: usize = 1 << 16,
/// The width of a stroke that gives none, in user units. SVG's is 1. It
/// stays 2 here, as the converter had it before it read lengths.
default_stroke_width: f32 = 2,
/// What `currentColor` is where no `color` attribute says.
default_color: SvgColor = .{ .col = black },
/// The size to draw at, in CSS pixels, as the size of an image or of a
/// background's tile is. A document with a `viewBox` is fitted to it by its
/// `preserveAspectRatio`. One without is drawn at its own `width` and
/// `height` and stretched to it, and a side the root gives no length for is
/// the viewport's. Null draws at the document's own size: its `width` and
/// `height`, a missing one of them taken from the other by its ratio, and
/// the size of its `viewBox` when it has neither.
viewport: ?Viewport = null,
/// The part of the image's URL after `#`, with its percent escapes decoded.
/// `Document.view` says which fragments change the picture.
fragment: ?[]const u8 = null,
/// Takes what the converter leaves out. Null logs each as a warning.
diagnostics: ?*Diagnostics = null,

/// The rectangle a document is drawn into, in CSS pixels, which need not be
/// whole.
pub const Viewport = struct {
    width: f32,
    height: f32,
};

const black: Color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };

pub const ConvertError = error{
    /// No viewport was given, and the document has no size of its own: no
    /// `width` and `height` that are lengths above zero, and no `viewBox`
    /// to take them from.
    NoWidthHeightDefined,
    /// The viewport given has a side that is zero, below zero or no
    /// number, or is larger than a TinyVG document can be.
    InvalidViewport,
    /// Elements nest deeper than `xml_max_nesting`, which a `use` that
    /// refers to itself also does.
    NestingTooDeep,
    /// The document draws more elements than `max_elements`.
    TooManyElements,
    /// The `d` of a `path` starts with a number.
    InvalidPathData,
    /// The `d` of a `path` holds a letter that is no command.
    UnknownCommand,
    /// A command in the `d` of a `path` has too few numbers or too many.
    InvalidValueCount,
    /// The `d` of a `path` holds what is no number.
    InvalidCharacter,
    /// The picture has more colors, or a path more parts, than TinyVG
    /// counts.
    OutOfRange,
} || Allocator.Error;

pub const Error = Document.ParseError || ConvertError;

const WriteError = ConvertError || std.Io.Writer.Error;

/// Converts the SVG document in `svg_bytes` to TinyVG. The caller frees the
/// result with `gpa`.
pub fn tvg_from_svg(gpa: Allocator, svg_bytes: []const u8, opts: Options) Error![]const u8 {
    var document = try Document.parse(gpa, svg_bytes, .{ .max_nesting = opts.xml_max_nesting });
    defer document.deinit();
    return convert(gpa, &document, opts);
}

/// Converts a document that is already read, so that one reading serves the
/// natural size and a picture at each size asked for. The caller frees the
/// result with `gpa`.
pub fn convert(gpa: Allocator, document: *const Document, options: Options) ConvertError![]u8 {
    var writer: std.Io.Writer.Allocating = .init(gpa);
    defer writer.deinit();
    write(gpa, document, options, &writer.writer) catch |err| switch (err) {
        // The writer fails only when it cannot grow.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return writer.toOwnedSlice();
}

fn write(gpa: Allocator, document: *const Document, options: Options, writer: *std.Io.Writer) WriteError!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const view = document.view(options.fragment);
    const size = try viewportSize(document, view, options);

    var converter: Converter = .{
        .arena = arena,
        .options = &options,
        .document = document,
        .elements_left = options.max_elements,
        .current_color = switch (options.default_color) {
            .col => |color| color,
            .att => black,
        },
    };
    try converter.collectColors();

    var builder = tvg.builder.create(writer);
    converter.builder = &builder;

    try builder.writeHeader(size.header_width, size.header_height, .@"1/4096", .u8888, .enhanced);
    const colors = try arena.alloc(Color, converter.colors.count());
    for (colors, converter.colors.keys()) |*color, key| color.* = key.toColor();
    builder.writeColorTable(colors) catch |err| switch (err) {
        error.UnsupportedColorEncoding => unreachable,
        else => |e| return e,
    };

    const root = document.root;
    try converter.reportDropped(root, .root);
    if (root.get("style")) |style| {
        if (try converter.background(style)) |color| {
            try converter.fillRectangle(color, size.width, size.height);
        }
    }

    const space: ?Space = if (view.view_box) |view_box|
        // SVG 2 §8.6: a viewBox of no width or no height draws nothing.
        if (view_box.hasArea()) .{
            .transform = .fit(view_box, view.aspect_ratio, 0, 0, size.width, size.height),
            .width = view_box.width,
            .height = view_box.height,
        } else null
    else space: {
        // A document with no viewBox is drawn at its own size and the
        // picture stretched to the viewport: a side the root gives as a
        // length is that long, however long the viewport's is. No
        // specification says so. css-images-3 §4.2 "CSS⇋Object
        // Negotiation" leaves to the object how it renders at a size that
        // is not its natural one, and WebKitGTK draws an image this way,
        // as if the root had a viewBox of its own size fitted without
        // regard to its ratio.
        const natural = document.naturalSize(options.fragment);
        const own: Transform.ViewBox = .{
            .x = 0,
            .y = 0,
            .width = natural.width orelse size.width,
            .height = natural.height orelse size.height,
        };
        if (!own.hasArea()) break :space null;
        break :space .{
            .transform = if (own.width == size.width and own.height == size.height)
                .identity
            else
                .fit(own, .{ .alignment = .none }, 0, 0, size.width, size.height),
            .width = own.width,
            .height = own.height,
        };
    };

    if (space) |root_space| {
        var properties: Properties = .{ .color = converter.current_color };
        try properties.read(&converter, root);
        if (!isHidden(root)) try converter.drawChildren(root, root_space, properties, 1);
    }

    try builder.writeEndOfFile();
}

const Size = struct {
    width: f32,
    height: f32,
    header_width: u32,
    header_height: u32,
};

/// The largest side of a picture: what a coordinate of it can reach.
const max_side = Transform.limit;

fn viewportSize(document: *const Document, view: Document.View, options: Options) ConvertError!Size {
    if (options.viewport) |viewport| {
        if (!isSide(viewport.width) or !isSide(viewport.height)) return error.InvalidViewport;
        return .{
            .width = viewport.width,
            .height = viewport.height,
            // A side that is not whole takes the next whole unit, so that
            // a reader that clips to the header cuts nothing off.
            .header_width = @intFromFloat(@ceil(viewport.width)),
            .header_height = @intFromFloat(@ceil(viewport.height)),
        };
    }
    // The default sizing algorithm of css-images-3 §4.3.1, with no size
    // specified and the viewBox as the default object size.
    const natural = document.naturalSize(options.fragment);
    var width = natural.width;
    var height = natural.height;
    if (natural.ratio) |ratio| {
        if (width == null and height != null) width = height.? * ratio;
        if (height == null and width != null) height = width.? / ratio;
    }
    if (width == null and height == null) {
        if (view.view_box) |view_box| {
            width = view_box.width;
            height = view_box.height;
        }
    }
    const w = width orelse return error.NoWidthHeightDefined;
    const h = height orelse return error.NoWidthHeightDefined;
    if (!isSide(w) or !isSide(h)) return error.NoWidthHeightDefined;
    return .{
        .width = w,
        .height = h,
        .header_width = @max(1, @as(u32, @intFromFloat(@round(w)))),
        .header_height = @max(1, @as(u32, @intFromFloat(@round(h)))),
    };
}

fn isSide(value: f32) bool {
    return std.math.isFinite(value) and value > 0 and value <= max_side;
}

/// The viewport an element is in: the map from its user space to the
/// picture, and what a percentage is taken of, in user units.
const Space = struct {
    transform: Transform,
    width: f32,
    height: f32,

    /// What a percentage of a length along no axis is taken of, by SVG 2
    /// §8.9 "Units".
    fn diagonal(space: Space) f32 {
        return @sqrt(space.width * space.width + space.height * space.height) / std.math.sqrt2;
    }
};

const Paint = union(enum) {
    none,
    color: Color,
};

const LineCap = enum { butt, round, square };

/// The properties an element hands to what it holds.
const Properties = struct {
    fill: Paint = .{ .color = black },
    stroke: Paint = .none,
    /// What `currentColor` stands for.
    color: Color,
    /// Null where no element on the way set one.
    stroke_width: ?Length = null,
    line_cap: LineCap = .butt,

    /// Takes what `element` sets.
    fn read(properties: *Properties, converter: *Converter, element: Document.Element) Allocator.Error!void {
        // `color` first, since `currentColor` on the same element means it.
        if (element.get("color")) |text| switch (try converter.readPaint(element, "color", text)) {
            .color => |color| properties.color = color,
            .none, .inherit, .current_color => {},
        };
        inline for (.{ "fill", "stroke" }) |name| {
            if (element.get(name)) |text| switch (try converter.readPaint(element, name, text)) {
                .none => @field(properties, name) = .none,
                .color => |color| @field(properties, name) = .{ .color = color },
                .current_color => @field(properties, name) = .{ .color = properties.color },
                .inherit => {},
            };
        }
        if (element.get("stroke-width")) |text| {
            if (element.length("stroke-width", false)) |width| {
                properties.stroke_width = width;
            } else if (!isKeyword(text, "inherit")) {
                try converter.report(.{ .invalid_value = .{ .element = element.name, .name = "stroke-width", .value = text } });
            }
        }
        if (element.get("stroke-linecap")) |text| {
            if (isKeyword(text, "butt")) {
                properties.line_cap = .butt;
            } else if (isKeyword(text, "round")) {
                properties.line_cap = .round;
            } else if (isKeyword(text, "square")) {
                properties.line_cap = .square;
            } else if (!isKeyword(text, "inherit")) {
                try converter.report(.{ .invalid_value = .{ .element = element.name, .name = "stroke-linecap", .value = text } });
            }
        }
    }
};

fn isKeyword(text: []const u8, keyword: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, text, &std.ascii.whitespace), keyword);
}

fn isHidden(element: Document.Element) bool {
    return isKeyword(element.get("display") orelse return false, "none");
}

const Kind = enum {
    group,
    rect,
    circle,
    ellipse,
    line,
    polyline,
    polygon,
    path,
    use,
    /// An element that draws nothing where it stands and that loses
    /// nothing by it.
    silent,
    /// An element that the converter cannot draw and whose children are no
    /// picture of their own.
    lost,

    const of: std.StaticStringMap(Kind) = .initComptime(.{
        .{ "g", .group },
        .{ "a", .group },
        .{ "rect", .rect },
        .{ "circle", .circle },
        .{ "ellipse", .ellipse },
        .{ "line", .line },
        .{ "polyline", .polyline },
        .{ "polygon", .polygon },
        .{ "path", .path },
        .{ "use", .use },
        .{ "title", .silent },
        .{ "desc", .silent },
        .{ "metadata", .silent },
        .{ "defs", .silent },
        .{ "symbol", .silent },
        .{ "view", .silent },
        .{ "clipPath", .lost },
        .{ "mask", .lost },
        .{ "marker", .lost },
        .{ "pattern", .lost },
        .{ "linearGradient", .lost },
        .{ "radialGradient", .lost },
        .{ "filter", .lost },
        .{ "style", .lost },
        .{ "script", .lost },
        .{ "text", .lost },
        .{ "image", .lost },
        .{ "foreignObject", .lost },
        .{ "svg", .lost },
    });
};

/// The attributes that change how an element is drawn and that the
/// converter does not read, each with the values that change nothing.
const dropped_attributes = [_]struct { []const u8, []const []const u8 }{
    .{ "transform", &.{""} },
    .{ "opacity", &.{ "1", "1.0", "100%" } },
    .{ "fill-opacity", &.{ "1", "1.0", "100%" } },
    .{ "stroke-opacity", &.{ "1", "1.0", "100%" } },
    .{ "clip-path", &.{"none"} },
    .{ "mask", &.{"none"} },
    .{ "filter", &.{"none"} },
    .{ "stroke-dasharray", &.{"none"} },
    .{ "marker-start", &.{"none"} },
    .{ "marker-mid", &.{"none"} },
    .{ "marker-end", &.{"none"} },
    .{ "visibility", &.{"visible"} },
};

const Converter = struct {
    arena: Allocator,
    options: *const Options,
    document: *const Document,
    builder: *tvg.builder.Builder(*std.Io.Writer) = undefined,
    colors: ColMap = .empty,
    current_color: Color,
    /// How many elements `draw` may still take.
    elements_left: usize,

    const PaintValue = union(enum) {
        none,
        inherit,
        current_color,
        color: Color,
    };

    fn report(converter: *Converter, err: Diagnostics.Error) Allocator.Error!void {
        return Diagnostics.report(converter.options.diagnostics, err);
    }

    /// Reads a paint without a word about one that does not read, which
    /// `readPaint` says once.
    fn parsePaint(text: []const u8) ?PaintValue {
        const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(trimmed, "transparent")) return .none;
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) return .inherit;
        if (std.ascii.eqlIgnoreCase(trimmed, "currentColor")) return .current_color;
        const parsed = svg_ut.svg_parsing.Color.parse(trimmed);
        if (trimmed.len == 0 or parsed.parser.err != null) return null;
        return .{ .color = .{
            .r = @as(f32, @floatFromInt(parsed.color.r)) / 255.0,
            .g = @as(f32, @floatFromInt(parsed.color.g)) / 255.0,
            .b = @as(f32, @floatFromInt(parsed.color.b)) / 255.0,
            .a = 1,
        } };
    }

    /// A paint that does not read, such as the `url()` of a gradient, is
    /// black, as it was before the converter said what it leaves out.
    fn readPaint(converter: *Converter, element: Document.Element, name: []const u8, text: []const u8) Allocator.Error!PaintValue {
        return parsePaint(text) orelse {
            try converter.report(.{ .invalid_value = .{ .element = element.name, .name = name, .value = text } });
            return .{ .color = black };
        };
    }

    /// Fills the color table: the default color, then each color of the
    /// document in its order.
    fn collectColors(converter: *Converter) Allocator.Error!void {
        try converter.addColor(converter.current_color);
        if (converter.document.root.get("style")) |style| {
            var declarations: DeclarationIterator = .{ .text = style };
            while (declarations.next()) |declaration| {
                if (!isBackground(declaration.property)) continue;
                switch (parsePaint(declaration.value) orelse continue) {
                    .color => |color| try converter.addColor(color),
                    .none, .inherit, .current_color => {},
                }
            }
        }
        try converter.collectColorsOf(converter.document.root);
        // What a shape is filled with where nothing sets a fill.
        try converter.addColor(black);
    }

    fn collectColorsOf(converter: *Converter, element: Document.Element) Allocator.Error!void {
        for (element.attributes) |attribute| {
            inline for (.{ "fill", "stroke", "color" }) |name| {
                if (std.mem.eql(u8, attribute.name, name)) {
                    const paint: PaintValue = parsePaint(attribute.value) orelse .{ .color = black };
                    switch (paint) {
                        .color => |color| try converter.addColor(color),
                        .none, .inherit, .current_color => {},
                    }
                }
            }
        }
        for (element.children) |child| try converter.collectColorsOf(child);
    }

    fn addColor(converter: *Converter, color: Color) Allocator.Error!void {
        const key: ColorHash = .fromColor(color);
        if (converter.colors.contains(key)) return;
        const index: u32 = @intCast(converter.colors.count());
        try converter.colors.put(converter.arena, key, index);
    }

    fn colorIndex(converter: *const Converter, color: Color) u32 {
        // `collectColors` read every color that `Properties.read` can.
        return converter.colors.get(.fromColor(color)).?;
    }

    /// The color that the `style` of the root gives its background, or
    /// null. Every other declaration there is left out and said.
    fn background(converter: *Converter, style: []const u8) Allocator.Error!?Color {
        var result: ?Color = null;
        var declarations: DeclarationIterator = .{ .text = style };
        while (declarations.next()) |declaration| {
            if (isBackground(declaration.property)) {
                if (parsePaint(declaration.value)) |paint| switch (paint) {
                    .color => |color| result = color,
                    .none => result = null,
                    .inherit, .current_color => {},
                } else try converter.report(.{ .invalid_value = .{
                    .element = converter.document.root.name,
                    .name = declaration.property,
                    .value = declaration.value,
                } });
            } else try converter.report(.{ .dropped_declaration = .{
                .element = converter.document.root.name,
                .property = declaration.property,
            } });
        }
        return result;
    }

    /// Says each attribute of `element` that would change its picture and
    /// that the converter does not read. The `style` of the root is read
    /// for its background, and any other `style` is such an attribute.
    fn reportDropped(converter: *Converter, element: Document.Element, place: enum { root, inside }) Allocator.Error!void {
        for (element.attributes) |attribute| {
            for (dropped_attributes) |dropped| {
                if (!std.mem.eql(u8, attribute.name, dropped[0])) continue;
                const value = std.mem.trim(u8, attribute.value, &std.ascii.whitespace);
                const is_harmless = for (dropped[1]) |harmless| {
                    if (std.ascii.eqlIgnoreCase(value, harmless)) break true;
                } else false;
                if (!is_harmless) try converter.report(.{ .dropped_attribute = .{ .element = element.name, .name = attribute.name } });
            }
        }
        if (place == .inside and element.get("style") != null) {
            try converter.report(.{ .dropped_attribute = .{ .element = element.name, .name = "style" } });
        }
    }

    fn drawChildren(converter: *Converter, parent: Document.Element, space: Space, properties: Properties, depth: usize) WriteError!void {
        for (parent.children) |child| try converter.draw(child, space, properties, depth);
    }

    fn draw(converter: *Converter, element: Document.Element, space: Space, inherited: Properties, depth: usize) WriteError!void {
        if (depth > converter.options.xml_max_nesting) return error.NestingTooDeep;
        if (converter.elements_left == 0) return error.TooManyElements;
        converter.elements_left -= 1;
        const kind = Kind.of.get(element.name) orelse {
            // An element of no known kind may be a group by another name.
            try converter.report(.{ .unknown_element = .{ .name = element.name } });
            return converter.drawChildren(element, space, inherited, depth + 1);
        };
        switch (kind) {
            .silent => return,
            .lost => return converter.report(.{ .unknown_element = .{ .name = element.name } }),
            else => {},
        }
        if (isHidden(element)) return;
        try converter.reportDropped(element, .inside);
        var properties = inherited;
        try properties.read(converter, element);

        var maker: NodeMaker = .init(converter.arena, space.transform);
        switch (kind) {
            .silent, .lost => unreachable,
            .group => return converter.drawChildren(element, space, properties, depth + 1),
            .use => return converter.drawUse(element, space, properties, depth),
            .rect => try converter.makeRect(&maker, element, space),
            .circle => try converter.makeCircle(&maker, element, space),
            .ellipse => try converter.makeEllipse(&maker, element, space),
            .line => if (try converter.makeLine(&maker, element, space, properties)) return,
            .polyline => try converter.makePoints(&maker, element, false),
            .polygon => try converter.makePoints(&maker, element, true),
            .path => try makePath(&maker, converter.arena, element.get("d") orelse ""),
        }
        if (try maker.segments()) |segments| try converter.writePath(segments, space, properties);
    }

    /// Draws what a `use` refers to in its place, by SVG 2 §5.5 "The 'use'
    /// element": moved by its `x` and `y`, and for a `symbol` fitted into
    /// the viewport that the `width` and `height` of the two make.
    fn drawUse(converter: *Converter, element: Document.Element, space: Space, properties: Properties, depth: usize) WriteError!void {
        const href = element.href() orelse return;
        const target = if (std.mem.startsWith(u8, href, "#")) converter.document.find(href[1..]) else null;
        const referenced = target orelse
            return converter.report(.{ .unresolved_reference = .{ .href = href } });
        const x = try converter.coordinate(element, "x", space.width);
        const y = try converter.coordinate(element, "y", space.height);

        const kind = Kind.of.get(referenced.name) orelse .lost;
        if (std.mem.eql(u8, referenced.name, "symbol")) {
            if (isHidden(referenced.*)) return;
            // A width or a height of auto on both is 100% (SVG 2 §5.4).
            const full: Length = .{ .value = 100, .unit = .percent };
            const own_width: ?Length = element.length("width", false) orelse referenced.length("width", false);
            const own_height: ?Length = element.length("height", false) orelse referenced.length("height", false);
            const width = (own_width orelse full).resolve(space.width);
            const height = (own_height orelse full).resolve(space.height);
            if (!(width > 0 and height > 0)) return;
            try converter.reportDropped(referenced.*, .inside);
            var symbol_properties = properties;
            try symbol_properties.read(converter, referenced.*);
            const inner: Space = if (referenced.viewBox()) |view_box| inner: {
                if (!view_box.hasArea()) return;
                break :inner .{
                    .transform = Transform.fit(view_box, referenced.aspectRatio() orelse .{}, x, y, width, height).then(space.transform),
                    .width = view_box.width,
                    .height = view_box.height,
                };
            } else .{
                .transform = Transform.translation(x, y).then(space.transform),
                .width = width,
                .height = height,
            };
            return converter.drawChildren(referenced.*, inner, symbol_properties, depth + 1);
        }
        switch (kind) {
            .silent, .lost => return converter.report(.{ .unresolved_reference = .{ .href = href } }),
            else => {},
        }
        const moved: Space = .{
            .transform = Transform.translation(x, y).then(space.transform),
            .width = space.width,
            .height = space.height,
        };
        return converter.draw(referenced.*, moved, properties, depth + 1);
    }

    /// The length of the attribute `name` in user units, zero when the
    /// element has none. One that does not read is said and is zero.
    fn coordinate(converter: *Converter, element: Document.Element, name: []const u8, percent_of: f32) Allocator.Error!f32 {
        return (try converter.optionalLength(element, name, percent_of, true)) orelse 0;
    }

    /// The length of a size, which cannot be below zero.
    fn extent(converter: *Converter, element: Document.Element, name: []const u8, percent_of: f32) Allocator.Error!?f32 {
        return converter.optionalLength(element, name, percent_of, false);
    }

    fn optionalLength(converter: *Converter, element: Document.Element, name: []const u8, percent_of: f32, allows_negative: bool) Allocator.Error!?f32 {
        const text = element.get(name) orelse return null;
        const length = element.length(name, allows_negative) orelse {
            if (!isKeyword(text, "auto")) try converter.report(.{ .invalid_value = .{ .element = element.name, .name = name, .value = text } });
            return null;
        };
        return length.resolve(percent_of);
    }

    /// A `rect`, by SVG 2 §7.4 and §7.5: a radius that is not given is the
    /// other one, and neither is more than half its side. A width or a
    /// height that is not given is zero, which draws nothing (§7.8).
    fn makeRect(converter: *Converter, maker: *NodeMaker, element: Document.Element, space: Space) WriteError!void {
        const width = try converter.extent(element, "width", space.width) orelse 0;
        const height = try converter.extent(element, "height", space.height) orelse 0;
        if (!(width > 0 and height > 0)) return;
        const x = try converter.coordinate(element, "x", space.width);
        const y = try converter.coordinate(element, "y", space.height);
        const given_rx = try converter.extent(element, "rx", space.width);
        const given_ry = try converter.extent(element, "ry", space.height);
        const rx = @min(given_rx orelse given_ry orelse 0, width / 2);
        const ry = @min(given_ry orelse given_rx orelse 0, height / 2);

        const yline_len = @max(0, height - ry * 2);
        const xline_len = @max(0, width - rx * 2);
        var p: Point = .{ .x = x + rx, .y = y };
        try maker.move(p, false);
        p.x += xline_len;
        try maker.line(p, false);
        p.x += rx;
        p.y += ry;
        try maker.elliptical_arc(rx, ry, 0, false, true, p, false);
        p.y += yline_len;
        try maker.line(p, false);
        p.x += -rx;
        p.y += ry;
        try maker.elliptical_arc(rx, ry, 0, false, true, p, false);
        p.x += -xline_len;
        try maker.line(p, false);
        p.x += -rx;
        p.y += -ry;
        try maker.elliptical_arc(rx, ry, 0, false, true, p, false);
        p.y += -yline_len;
        try maker.line(p, false);
        p.x += rx;
        p.y += -ry;
        try maker.elliptical_arc(rx, ry, 0, false, true, p, false);
        try maker.flush();
    }

    /// A `circle`. Its `r` is a length along no axis (SVG 2 §7.3), and one
    /// of zero draws nothing.
    fn makeCircle(converter: *Converter, maker: *NodeMaker, element: Document.Element, space: Space) WriteError!void {
        const r = try converter.extent(element, "r", space.diagonal()) orelse 0;
        if (!(r > 0)) return;
        const cx = try converter.coordinate(element, "cx", space.width);
        const cy = try converter.coordinate(element, "cy", space.height);
        try maker.move(.{ .x = cx - r, .y = cy }, false);
        try maker.circular_arc(r, true, false, .{ .x = cx + r, .y = cy }, false);
        try maker.circular_arc(r, true, false, .{ .x = cx - r, .y = cy }, false);
        try maker.flush();
    }

    /// An `ellipse`, whose radius that is not given is the other one.
    fn makeEllipse(converter: *Converter, maker: *NodeMaker, element: Document.Element, space: Space) WriteError!void {
        const given_rx = try converter.extent(element, "rx", space.width);
        const given_ry = try converter.extent(element, "ry", space.height);
        const rx = given_rx orelse given_ry orelse 0;
        const ry = given_ry orelse given_rx orelse 0;
        if (!(rx > 0 and ry > 0)) return;
        const cx = try converter.coordinate(element, "cx", space.width);
        const cy = try converter.coordinate(element, "cy", space.height);
        try maker.move(.{ .x = cx - rx, .y = cy }, false);
        try maker.elliptical_arc(rx, ry, 0, false, false, .{ .x = cx + rx, .y = cy }, false);
        try maker.elliptical_arc(rx, ry, 0, false, false, .{ .x = cx - rx, .y = cy }, false);
        try maker.flush();
    }

    /// A `line`. One whose cap is round goes to the maker as a stroke, and
    /// the function returns false. One whose cap is butt or square is
    /// written here as the rectangle its stroke fills, since a reader of
    /// TinyVG draws every cap round, and the function returns true.
    fn makeLine(converter: *Converter, maker: *NodeMaker, element: Document.Element, space: Space, properties: Properties) WriteError!bool {
        const from: Point = .{
            .x = try converter.coordinate(element, "x1", space.width),
            .y = try converter.coordinate(element, "y1", space.height),
        };
        const to: Point = .{
            .x = try converter.coordinate(element, "x2", space.width),
            .y = try converter.coordinate(element, "y2", space.height),
        };
        if (properties.line_cap == .round) {
            try maker.move(from, false);
            try maker.line(to, false);
            try maker.flush();
            return false;
        }
        const color = switch (properties.stroke) {
            .none => return true,
            .color => |color| color,
        };
        const half = converter.strokeWidth(properties, space) / 2;
        if (!(half > 0)) return true;
        const dx = to.x - from.x;
        const dy = to.y - from.y;
        const len = @sqrt(dx * dx + dy * dy);
        // A line of no length has no direction: a butt cap leaves nothing
        // of it, and a square cap a square along the axes.
        if (len == 0 and properties.line_cap == .butt) return true;
        const along: Point = if (len == 0) .{ .x = half, .y = 0 } else .{ .x = dx / len * half, .y = dy / len * half };
        const across: Point = .{ .x = -along.y, .y = along.x };
        const past: Point = if (properties.line_cap == .square) along else .{ .x = 0, .y = 0 };
        const start: Point = .{ .x = from.x - past.x, .y = from.y - past.y };
        const end: Point = .{ .x = to.x + past.x, .y = to.y + past.y };
        try maker.move(.{ .x = start.x + across.x, .y = start.y + across.y }, false);
        try maker.line(.{ .x = end.x + across.x, .y = end.y + across.y }, false);
        try maker.line(.{ .x = end.x - across.x, .y = end.y - across.y }, false);
        try maker.line(.{ .x = start.x - across.x, .y = start.y - across.y }, false);
        try maker.close();
        if (try maker.segments()) |segments| {
            try converter.builder.writeFillPath(.{ .flat = converter.colorIndex(color) }, segments);
        }
        return true;
    }

    /// A `polyline`, or a `polygon` when `is_closed`. A list that holds
    /// what is no number, or a last number with no partner, is said.
    fn makePoints(converter: *Converter, maker: *NodeMaker, element: Document.Element, is_closed: bool) WriteError!void {
        const text = element.get("points") orelse return;
        var numbers: Document.NumberIterator = .{ .text = text };
        var count: usize = 0;
        const is_whole = while (true) {
            const x = (numbers.next() catch break false) orelse break true;
            const y = (numbers.next() catch break false) orelse break false;
            if (count == 0) try maker.move(.{ .x = x, .y = y }, false) else try maker.line(.{ .x = x, .y = y }, false);
            count += 1;
        };
        // SVG 2 §10.5: the points before the fault are still drawn.
        if (!is_whole) try converter.report(.{ .invalid_value = .{ .element = element.name, .name = "points", .value = text } });
        if (count < 2) return;
        if (is_closed) try maker.close() else try maker.flush();
    }

    fn strokeWidth(converter: *const Converter, properties: Properties, space: Space) f32 {
        const width: Length = properties.stroke_width orelse .{ .value = converter.options.default_stroke_width, .unit = .number };
        return width.resolve(space.diagonal());
    }

    /// Writes a path as its fill and then its stroke.
    fn writePath(converter: *Converter, segments: []Segment, space: Space, properties: Properties) WriteError!void {
        switch (properties.fill) {
            .none => {},
            .color => |color| try converter.builder.writeFillPath(.{ .flat = converter.colorIndex(color) }, segments),
        }
        const color = switch (properties.stroke) {
            .none => return,
            .color => |color| color,
        };
        const stroke_width = space.transform.length(converter.strokeWidth(properties, space));
        // SVG 2 §13.5.3: a stroke of no width is not painted. TinyVG would
        // draw it one pixel wide.
        if (!(stroke_width > 0)) return;
        for (segments) |*segment| {
            const nodes = try converter.arena.dupe(Node, segment.commands);
            for (nodes) |*node| switch (node.*) {
                inline else => |*data| data.line_width = stroke_width,
            };
            segment.commands = nodes;
        }
        try converter.builder.writeDrawPath(.{ .flat = converter.colorIndex(color) }, stroke_width, segments);
    }

    /// Writes the viewport as one filled rectangle.
    fn fillRectangle(converter: *Converter, color: Color, width: f32, height: f32) WriteError!void {
        var maker: NodeMaker = .init(converter.arena, .identity);
        try maker.move(.{ .x = 0, .y = 0 }, false);
        try maker.line(.{ .x = width, .y = 0 }, false);
        try maker.line(.{ .x = width, .y = height }, false);
        try maker.line(.{ .x = 0, .y = height }, false);
        try maker.close();
        if (try maker.segments()) |segments| {
            try converter.builder.writeFillPath(.{ .flat = converter.colorIndex(color) }, segments);
        }
    }
};

fn isBackground(property: []const u8) bool {
    return std.ascii.eqlIgnoreCase(property, "background") or std.ascii.eqlIgnoreCase(property, "background-color");
}

/// The declarations of a `style` attribute: `property: value` with `;`
/// between them.
const DeclarationIterator = struct {
    text: []const u8,
    index: usize = 0,

    const Declaration = struct {
        property: []const u8,
        value: []const u8,
    };

    fn next(it: *DeclarationIterator) ?Declaration {
        while (it.index < it.text.len) {
            const end = std.mem.indexOfScalarPos(u8, it.text, it.index, ';') orelse it.text.len;
            const declaration = it.text[it.index..end];
            it.index = @min(end + 1, it.text.len);
            const colon = std.mem.indexOfScalar(u8, declaration, ':') orelse continue;
            const property = std.mem.trim(u8, declaration[0..colon], &std.ascii.whitespace);
            if (property.len == 0) continue;
            return .{
                .property = property,
                .value = std.mem.trim(u8, declaration[colon + 1 ..], &std.ascii.whitespace),
            };
        }
        return null;
    }
};

fn point(x: f32, y: f32) Point {
    return .{ .x = x, .y = y };
}

/// Hands the commands of a path's `d` to the maker.
fn makePath(maker: *NodeMaker, arena: Allocator, d: []const u8) WriteError!void {
    if (std.mem.trim(u8, d, &std.ascii.whitespace).len == 0) return;
    const commands = try svg_ut.parse_path_data(arena, d);
    for (commands) |cmd| {
        switch (cmd.node_type) {
            .move_to, .line_to => {
                // [x, y]
                if (cmd.values.len % 2 != 0) return error.InvalidValueCount;
                for (cmd.values, 0..) |_, i| {
                    if (i % 2 == 0) {
                        const x = cmd.values[i];
                        const y = cmd.values[i + 1];
                        if (i == 0 and cmd.node_type == .move_to) {
                            try maker.move(point(x, y), cmd.rel);
                        } else {
                            try maker.line(point(x, y), cmd.rel);
                        }
                    }
                }
            },
            .horizontal_line_to, .vertical_line_to => {
                // [x] or [y]
                for (cmd.values) |v| {
                    if (cmd.node_type == .horizontal_line_to) {
                        try maker.horiz(v, cmd.rel);
                    } else try maker.vert(v, cmd.rel);
                }
            },
            .curve_to => {
                // [x1 y1 x2 y2 x y] (multiple sets allowed)
                if (cmd.values.len % 6 != 0) return error.InvalidValueCount;
                var i: usize = 0;
                while (i + 5 < cmd.values.len) : (i += 6) {
                    try maker.curve_to(
                        point(cmd.values[i], cmd.values[i + 1]),
                        point(cmd.values[i + 2], cmd.values[i + 3]),
                        point(cmd.values[i + 4], cmd.values[i + 5]),
                        cmd.rel,
                    );
                }
            },
            .smooth_curve_to => {
                // [x2 y2 x y]
                if (cmd.values.len % 4 != 0) return error.InvalidValueCount;
                var i: usize = 0;
                while (i + 3 < cmd.values.len) : (i += 4) {
                    try maker.smooth_curve_to(
                        point(cmd.values[i], cmd.values[i + 1]),
                        point(cmd.values[i + 2], cmd.values[i + 3]),
                        cmd.rel,
                    );
                }
            },
            .quadratic_bezier_curve_to => {
                // [x1 y1 x y]
                if (cmd.values.len % 4 != 0) return error.InvalidValueCount;
                var i: usize = 0;
                while (i + 3 < cmd.values.len) : (i += 4) {
                    try maker.quadratic_bezier_curve_to(
                        point(cmd.values[i], cmd.values[i + 1]),
                        point(cmd.values[i + 2], cmd.values[i + 3]),
                        cmd.rel,
                    );
                }
            },
            .smooth_quadratic_bezier_curve_to => {
                // [x y]
                if (cmd.values.len % 2 != 0) return error.InvalidValueCount;
                for (cmd.values, 0..) |_, i| {
                    if (i % 2 == 0) {
                        try maker.smooth_quadratic_bezier_curve_to(
                            point(cmd.values[i], cmd.values[i + 1]),
                            cmd.rel,
                        );
                    }
                }
            },
            .elliptical_arc => {
                // [rx ry x-axis-rotation large-arc-flag sweep-flag x y]
                if (cmd.values.len % 7 != 0) return error.InvalidValueCount;
                var i: usize = 0;
                while (i + 6 < cmd.values.len) : (i += 7) {
                    const rx = cmd.values[i];
                    const ry = cmd.values[i + 1];
                    const rotation = cmd.values[i + 2];
                    const large_arc = cmd.values[i + 3] != 0;
                    const sweep = cmd.values[i + 4] != 0;
                    try maker.elliptical_arc(rx, ry, rotation, large_arc, sweep, point(cmd.values[i + 5], cmd.values[i + 6]), cmd.rel);
                }
            },
            .close_path => {
                try maker.close();
            },
        }
    }
    try maker.flush();
}

test {
    _ = @import("conversion_test.zig");
}
