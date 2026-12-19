# svg2tvg - convert svg to tvg and render tvg to image!

This is a fork of [zig-lib-svg2tvg](https://github.com/nat3Github/zig-lib-svg2tvg)
that builds with Zig master and draws an SVG at the size you ask for. It is upstream commit
e3042a1 with these changes, and it depends on the [xml fork](https://github.com/gro-a-tog/xml).
It is tested with Zig 0.18.0-dev.1754+00727894f, and `build.zig.zon` names
0.18.0-dev.1727+dc7c69682 as the minimum. Fetch the `zig-master` branch:
`zig fetch --save git+https://github.com/gro-a-tog/svg2tvg#zig-master`.

Beyond the port to Zig master, the fork changes:

- **Units and viewports.** It reads lengths with their units and draws a document for a
  viewport you choose, fitted by `viewBox` and `preserveAspectRatio`. Upstream reads bare
  numbers only, so `8px` or `50%` fails.
- **Natural size.** `Document.naturalSize` returns a document's natural width, height and
  ratio, which a browser needs to size an SVG background.
- **More of SVG.** It reads `use`, `symbol`, a `view` that the URL fragment names, and the
  background in the root's `style`.
- **Diagnostics.** It reports each element and attribute that it leaves out. Upstream drops
  them silently.
- **Element limit.** A document that draws more than `max_elements` elements fails with
  `error.TooManyElements`, so a small file of nested `use` elements cannot ask for millions of
  shapes.
- **Fixes.** The first point of each path segment is scaled by the `viewBox` like the others.
  Shapes inside a `clipPath` or a `mask` are no longer drawn. A document that paints with
  `currentColor` under a root with `fill="none"` is no longer empty.

The programs in `examples/` still target an older Zig and do not build.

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

- `tvg_from_svg(gpa, svg_bytes, options)` converts the bytes of an SVG document to TinyVG. The
  caller frees the result with `gpa`.
- `Document.parse(gpa, svg_bytes, .{})` parses a document once. `document.naturalSize(fragment)`
  returns its natural width, height and aspect ratio, as SVG 2 §8.12 defines them for an
  embedded image. Each of the three is optional. `convert(gpa, &document, options)` converts the
  parsed document, and you can call it as often as you need, for example once for each size.
- `Options` is the struct of `src/conversion.zig`, whose fields are the options. Each field has
  a default:
  - `viewport` is the size to draw at, in CSS pixels, which need not be whole numbers.
    Percentages resolve against the viewport, or against the `viewBox`, which
    `preserveAspectRatio` fits into the viewport. Without a viewport, the converter draws the
    document at its own size. If the document has no size, it fails with
    `error.NoWidthHeightDefined`.
  - `fragment` is the part of the image URL after `#`: the `id` of a `view` element, or
    `svgView(viewBox(...))`.
  - `diagnostics` collects everything the converter leaves out. Without it, the converter logs
    each one as a warning through `std.log`.
  - `default_stroke_width` is 2. Pass 1 to get SVG's default.
  - `default_color` is the color that `currentColor` stands for when no `color` attribute sets
    one. It is black by default.
  - `max_elements` limits how many elements a document may draw. The default is 65,536. An
    element that a `use` refers to counts each time it is drawn. A document that draws more
    fails with `error.TooManyElements`.
  - `xml_max_nesting` limits how deep elements may nest, with each `use` counted together with
    what it refers to. The default is 256. A document that nests deeper fails with
    `error.NestingTooDeep`.
- One unit of the TinyVG output is one CSS pixel of the viewport. The TinyVG header holds the
  viewport size, rounded up.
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

The converter reads:

- The elements `svg`, `g`, `a`, `rect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`,
  `path`, `use` and `symbol`.
- The attributes `fill`, `stroke`, `stroke-width`, `color` and `display="none"`, and
  `stroke-linecap` on a `line`.
- Lengths in any absolute unit, in percent, and in `em` and `ex` for a 16-pixel font.
- `viewBox` and `preserveAspectRatio` on the root, on a `view` and on a `symbol`.
- The `background` or `background-color` property in the root's `style` attribute.

The converter does not read the following, and reports each one in `diagnostics`: `transform`,
opacity, clipping, masks, gradients, patterns, filters, markers, dashes, text, images, a nested
`svg`, style sheets, and any `style` attribute except the root's. TinyVG has no line caps or
joins, and TinyVG renderers draw both round.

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
