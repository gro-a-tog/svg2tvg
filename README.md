# svg2tvg - convert svg to tvg and render tvg to image!

This is a fork of [zig-lib-svg2tvg](https://github.com/nat3Github/zig-lib-svg2tvg) whose
`zig-master` branch builds with Zig master (tested with 0.18.0-dev.1754+00727894f) and depends on
the matching xml fork. It starts from 2c72af8, the commit dvui depends on. Beyond what Zig master
breaks, it reads lengths with their units, draws for a viewport, and tells an image's natural
size, which a browser's backgrounds need.

- dependency name: svg2tvg, module name: svg2tvg
- `zig build test` runs the tests

## status / background

- the main goal is to convert and render icons
- there is a z2d based renderer, that has options to overwrite color and stroke width, but its source is not vendored anymore in src/ to simplify dependencies, instead it lives in the examples/ folder, feel free to copy it from there if you need raster based rendering!
- if you need triangle based rendering using svg2tvg, its implemented and vendored inside dvui's icon rendering pipeline
- only a small subset of svg is supported
- related project: [zig-lib-icons](https://github.com/nat3Github/zig-lib-icons/tree/main)
- as of now used in the [dvui](https://github.com/david-vanderson/dvui) project as part of rendering svg/tvg icons

# api

- `tvg_from_svg(gpa, svg_bytes, options)` converts the bytes of an SVG document to TinyVG.
- `Document.parse(gpa, svg_bytes, .{})` reads a document once. `document.naturalSize(fragment)`
  gives its natural width, height and ratio, each of them optional, as SVG 2 §8.12 has them for
  an embedded image, and `convert(gpa, &document, options)` makes a picture of it, as often as
  the caller wants one.
- `Options` are the fields of `src/conversion.zig`, each with a default:
  - `viewport` is the size to draw at, in CSS pixels that need not be whole. A percentage is taken
    of it, or of the `viewBox`, which `preserveAspectRatio` fits into it. Without a viewport the
    document is drawn at its own size, and `error.NoWidthHeightDefined` says that it has none.
  - `fragment` is the part of the image's URL after `#`: the `id` of a `view` element, or
    `svgView(viewBox(...))`.
  - `diagnostics` takes each thing the converter left out. Without it each is a warning of
    `std.log`.
  - `default_stroke_width` is 2. Pass 1 for SVG's own.
  - `default_color` is what `currentColor` means.
  - `max_elements` is how many elements a document may draw, 65,536 unless you say. Each
    element a `use` refers to counts every time it is drawn, and a document that draws more
    fails with `error.TooManyElements`.
- One unit of the TinyVG document is one CSS pixel of the viewport. Its header holds the
  viewport's size, rounded up.
- `tvg.parse` reads a TinyVG document.

## usage:

```zig
const svg2tvg = @import("svg2tvg");

test "the natural size, and a picture for a viewport" {
    const gpa = std.testing.allocator;
    var document = try svg2tvg.Document.parse(gpa, svg_bytes, .{});
    defer document.deinit();

    const natural = document.naturalSize(null);
    _ = natural.width orelse 300;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: svg2tvg.Diagnostics = .{ .arena = arena.allocator() };
    const tvg_bytes = try svg2tvg.convert(gpa, &document, .{
        .viewport = .{ .width = 100, .height = 37.5 },
        .diagnostics = &diagnostics,
    });
    defer gpa.free(tvg_bytes);
    for (diagnostics.errors.items) |left_out| std.log.info("{f}", .{left_out});
}
```

## what is read

- `svg`, `g`, `a`, `rect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`, `path`, `use` and
  `symbol`, with `fill`, `stroke`, `stroke-width`, `stroke-linecap` on a `line`, `color` and
  `display="none"`.
- A length in any absolute unit, in `em` and `ex` of a font of 16 pixels, and in percent.
- `viewBox` and `preserveAspectRatio` on the root, on a `view` and on a `symbol`.
- The background of the root's `style`.

Not read, and said in `diagnostics`: `transform`, opacity, clipping, masks, gradients, patterns,
filters, markers, dashes, text, images, a nested `svg`, style sheets, and any `style` but the
root's. TinyVG has no line caps or joins, and its readers draw both round.

## Credit:

- Chris Marchesi: https://github.com/vancluever/z2d (used to render tvg as image)
- Ian Johnson: https://github.com/ianprime0509/zig-xml (used for parsing xml)
- Chris Marchesi: https://github.com/vancluever/zig-svg (for svg color attribute parsing)
- https://github.com/TinyVG/sdk/tree/main (used for writing tvg)

## Licence

- this library is under MIT
- svg.zig from https://github.com/vancluever/zig-svg is MPL licenced
- z2d is MPL licenced
- zig-xml is under 0BSD
- tinyVG/sdk is under MIT
