//! Converts SVG to TinyVG, and reads and writes TinyVG.
//!
//! `tvg_from_svg` converts the bytes of an SVG document. A caller that
//! needs an image's natural size, or the picture at more than one size,
//! reads a `Document` once and hands it to `convert`.

pub const ut = @import("util.zig");
pub const svg_ut = @import("svg-util.zig");
const tinyvg2 = @import("tinyvg/tinyvg.zig");
pub const tvg = tinyvg2;
pub const tvg_parsing = @import("tinyvg/parsing.zig");
pub const conversion = @import("conversion.zig");
pub const tvg_from_svg = conversion.tvg_from_svg;

pub const Document = @import("Document.zig");
pub const Diagnostics = @import("Diagnostics.zig");
pub const Length = @import("Length.zig");
pub const Transform = @import("Transform.zig");
pub const Options = conversion;
pub const Viewport = conversion.Viewport;
pub const NaturalSize = Document.NaturalSize;
pub const convert = conversion.convert;

pub const Color = tvg.Color;

test "Typecheck everything" {
    // Force the compiler to typecheck these modules
    _ = .{ tvg_from_svg, conversion };
}

test {
    _ = svg_ut;
    _ = Document;
    _ = Diagnostics;
    _ = Length;
    _ = Transform;
    _ = conversion;
}
