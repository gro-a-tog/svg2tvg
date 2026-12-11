//! A length as an SVG attribute holds one: a number with a unit, or a
//! percentage. SVG 2 §8.9 "Units" takes its lengths from CSS Values and
//! Units, where a number with no unit is a user unit and a user unit is one
//! px.
//!
//! Modelled on std/SemanticVersion.zig for its shape, a file that is a small
//! value type with a `parse` that returns a named error, and on
//! `parseIntSizeSuffix` of std/fmt.zig, which reads a number and the suffix
//! that scales it.

const std = @import("std");

const Length = @This();

value: f32,
unit: Unit,

pub const Unit = enum {
    /// No unit, which SVG reads as a user unit.
    number,
    px,
    in,
    cm,
    mm,
    q,
    pt,
    pc,
    em,
    ex,
    percent,
};

/// The font size that `em` and `ex` go by. The converter reads no
/// `font-size`, so this is the `medium` that CSS starts from.
pub const font_size = 16;

pub const zero: Length = .{ .value = 0, .unit = .number };

pub const ParseError = error{
    /// The text is no number, or what follows its number is no unit.
    InvalidLength,
};

/// Reads a length or a percentage, with white space around it. A unit is
/// read in either case, as CSS reads one.
pub fn parse(text: []const u8) ParseError!Length {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    const number_len = numberLen(trimmed);
    if (number_len == 0) return error.InvalidLength;
    const value = std.fmt.parseFloat(f32, trimmed[0..number_len]) catch return error.InvalidLength;
    if (!std.math.isFinite(value)) return error.InvalidLength;
    const suffix = trimmed[number_len..];
    if (suffix.len == 0) return .{ .value = value, .unit = .number };
    if (std.mem.eql(u8, suffix, "%")) return .{ .value = value, .unit = .percent };
    inline for (.{ .px, .in, .cm, .mm, .q, .pt, .pc, .em, .ex }) |unit| {
        if (std.ascii.eqlIgnoreCase(suffix, @tagName(@as(Unit, unit)))) return .{ .value = value, .unit = unit };
    }
    return error.InvalidLength;
}

/// How many bytes at the start of `text` are a CSS number: a sign, digits
/// with or without a fraction, and an exponent. An `e` that no digit follows
/// starts a unit, such as `em`, and ends the number.
pub fn numberLen(text: []const u8) usize {
    var i: usize = 0;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    const digits_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    var digits = i - digits_start;
    if (i + 1 < text.len and text[i] == '.' and std.ascii.isDigit(text[i + 1])) {
        i += 1;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        digits += 1;
    }
    if (digits == 0) return 0;
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var j = i + 1;
        if (j < text.len and (text[j] == '+' or text[j] == '-')) j += 1;
        if (j < text.len and std.ascii.isDigit(text[j])) {
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
            i = j;
        }
    }
    return i;
}

/// Whether the length is a percentage, which has no size until it is known
/// what it is a percentage of.
pub fn isPercentage(length: Length) bool {
    return length.unit == .percent;
}

/// The length in user units. `percent_of` is what a percentage is taken of,
/// in user units, and no other unit reads it.
pub fn resolve(length: Length, percent_of: f32) f32 {
    return switch (length.unit) {
        .number, .px => length.value,
        .in => length.value * 96,
        .cm => length.value * (96.0 / 2.54),
        .mm => length.value * (96.0 / 25.4),
        .q => length.value * (96.0 / 101.6),
        .pt => length.value * (96.0 / 72.0),
        .pc => length.value * 16,
        .em => length.value * font_size,
        // CSS Values takes half an em where the font's x-height is unknown.
        .ex => length.value * (font_size / 2),
        .percent => length.value / 100 * percent_of,
    };
}

test "a length keeps its unit" {
    const testing = std.testing;
    try testing.expectEqual(Length{ .value = 8, .unit = .number }, try parse("8"));
    try testing.expectEqual(Length{ .value = 8, .unit = .px }, try parse("8px"));
    try testing.expectEqual(Length{ .value = 8, .unit = .mm }, try parse("8mm"));
    try testing.expectEqual(Length{ .value = 8, .unit = .em }, try parse("8em"));
    try testing.expectEqual(Length{ .value = 100, .unit = .percent }, try parse("100%"));
    try testing.expectEqual(Length{ .value = -0.5, .unit = .in }, try parse(" -.5IN\n"));
    try testing.expectEqual(Length{ .value = 1200, .unit = .ex }, try parse("1.2e3ex"));
    try testing.expectEqual(Length{ .value = 2, .unit = .em }, try parse("2em"));
}

test "what is no length is refused" {
    const testing = std.testing;
    try testing.expectError(error.InvalidLength, parse(""));
    try testing.expectError(error.InvalidLength, parse("px"));
    try testing.expectError(error.InvalidLength, parse("8 px"));
    try testing.expectError(error.InvalidLength, parse("8furlongs"));
    try testing.expectError(error.InvalidLength, parse("8%%"));
    try testing.expectError(error.InvalidLength, parse("."));
}

test "a length resolves by its unit" {
    const testing = std.testing;
    try testing.expectEqual(8, (try parse("8px")).resolve(50));
    try testing.expectEqual(96, (try parse("1in")).resolve(50));
    try testing.expectApproxEqAbs(30.236221, (try parse("8mm")).resolve(50), 1e-4);
    try testing.expectEqual(128, (try parse("8em")).resolve(50));
    try testing.expectEqual(16, (try parse("12pt")).resolve(50));
    try testing.expectEqual(25, (try parse("50%")).resolve(50));
    try testing.expect((try parse("50%")).isPercentage());
    try testing.expect(!(try parse("50")).isPercentage());
}

test "a number ends where its unit starts" {
    const testing = std.testing;
    try testing.expectEqual(3, numberLen("1e3"));
    try testing.expectEqual(1, numberLen("1em"));
    try testing.expectEqual(4, numberLen("-1.5,3"));
    try testing.expectEqual(2, numberLen("10-20"));
    try testing.expectEqual(0, numberLen("-"));
    try testing.expectEqual(2, numberLen(".5.5"));
    try testing.expectEqual(1, numberLen("5."));
}
