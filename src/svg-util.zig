const root = @import("root.zig");
const std = @import("std");
const NumberIterator = @import("Document.zig").NumberIterator;

pub const NodeType = enum {
    move_to,
    close_path,
    line_to,
    horizontal_line_to,
    vertical_line_to,
    curve_to,
    smooth_curve_to,
    quadratic_bezier_curve_to,
    smooth_quadratic_bezier_curve_to,
    elliptical_arc,
};

pub const Command = struct {
    node_type: NodeType,
    rel: bool,
    values: []const f32,
};

/// The commands of path data, by the grammar of SVG 2 §9.3.9, each with all
/// the numbers that follow its letter. The result is in `arena`.
pub fn parse_path_data(arena: std.mem.Allocator, d: []const u8) ![]Command {
    var commands: std.ArrayList(Command) = .empty;
    var numbers: NumberIterator = .{ .text = d };
    while (numbers.peek()) |letter| {
        if (!std.ascii.isAlphabetic(letter)) return if (commands.items.len == 0) error.InvalidPathData else error.InvalidCharacter;
        const node_type = try map_command_to_node(letter);
        numbers.index += 1;
        var values: std.ArrayList(f32) = .empty;
        while (numbers.peek()) |first| {
            if (std.ascii.isAlphabetic(first)) break;
            const place = values.items.len % 7;
            if (node_type == .elliptical_arc and (place == 3 or place == 4)) {
                // A flag is one digit, which nothing need part from what is next.
                if (first != '0' and first != '1') return error.InvalidPathData;
                numbers.index += 1;
                try values.append(arena, @floatFromInt(first - '0'));
                continue;
            }
            const value = numbers.next() catch return error.InvalidCharacter;
            if (!std.math.isFinite(value.?)) return error.InvalidPathData;
            try values.append(arena, value.?);
        }
        try commands.append(arena, .{ .node_type = node_type, .rel = std.ascii.isLower(letter), .values = values.items });
    }
    return commands.items;
}

fn expectNumbers(expected: []const f32, d: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const commands = try parse_path_data(arena.allocator(), d);
    try std.testing.expectEqualSlices(f32, expected, commands[commands.len - 1].values);
}

test "a number of path data ends where the next begins" {
    try expectNumbers(&.{ 1.5, 0.5, -2, 3 }, "M1.5.5-2+3");
    try expectNumbers(&.{ 1e-5, -3, 200, 1000 }, "M1e-5-3 2e+2,1E3");
    try expectNumbers(&.{ 1, 1, 0, 0, 1, 10, 10 }, "M0 0a1 1 0 0110 10");
    try expectNumbers(&.{ 1, 1, 0, 1, 0, 0.5, 6 }, "M0 0a1 1 0 1 0.5 6");
}

test "path data with a number that is too large or too small to be exact stops no program" {
    try expectNumbers(&.{ 1e-40, 0 }, "M1e-40 1e-60");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidPathData, parse_path_data(arena.allocator(), "M1e40 0"));
    try std.testing.expectError(error.InvalidPathData, parse_path_data(arena.allocator(), "1 2"));
    try std.testing.expectError(error.InvalidPathData, parse_path_data(arena.allocator(), "M0 0 A1 1 0 2 0 3 3"));
    try std.testing.expectError(error.UnknownCommand, parse_path_data(arena.allocator(), "M0 0 X1"));
    try std.testing.expectError(error.InvalidCharacter, parse_path_data(arena.allocator(), "M0 #"));
    try std.testing.expectEqual(0, (try parse_path_data(arena.allocator(), " ")).len);
}

fn map_command_to_node(c: u8) !NodeType {
    return switch (std.ascii.toLower(c)) {
        'm' => NodeType.move_to,
        'z' => NodeType.close_path,
        'l' => NodeType.line_to,
        'h' => NodeType.horizontal_line_to,
        'v' => NodeType.vertical_line_to,
        'c' => NodeType.curve_to,
        's' => NodeType.smooth_curve_to,
        'q' => NodeType.quadratic_bezier_curve_to,
        't' => NodeType.smooth_quadratic_bezier_curve_to,
        'a' => NodeType.elliptical_arc,
        else => error.UnknownCommand,
    };
}

pub const SvgColorAttribute = enum {
    none,
    inherit,
    currentColor,
};
pub const svg_parsing = @import("svg-vancluever.zig");
pub const Color = root.tvg.Color;
pub const SvgColorTag = enum {
    att,
    col,
};
/// TODO: Svg Color inheritance handling of overriding values inside containers
/// (Stack) -> Color Resolving
pub const SvgColor = union(SvgColorTag) {
    att: SvgColorAttribute,
    col: Color,
    pub const none: SvgColor = .{ .att = .none };
    pub const inherit: SvgColor = .{ .att = .inherit };
    pub const currentColor: SvgColor = .{ .att = .currentColor };

    pub fn parseColor(val: []const u8) SvgColor {
        const trimmed = std.mem.trim(u8, val, " ");
        if (std.mem.eql(u8, trimmed, "none")) {
            return none;
        }
        if (std.mem.eql(u8, trimmed, "inherit")) {
            return inherit;
        }
        if (std.mem.eql(u8, trimmed, "currentColor")) {
            return currentColor;
        }
        const parsed = svg_parsing.Color.parse(val).color;
        const hex_col = SvgColor{
            .col = Color_from(parsed, 1.0),
        };
        return hex_col;
    }
    fn normalize_u8(u: u8) f32 {
        const x: f32 = @floatFromInt(u);
        return x / 255.0;
    }
    fn Color_from(col: svg_parsing.Color, alpha_normalized: f32) Color {
        return Color{
            .r = normalize_u8(col.r),
            .g = normalize_u8(col.g),
            .b = normalize_u8(col.b),
            .a = std.math.clamp(alpha_normalized, 0, 1),
        };
    }
};
