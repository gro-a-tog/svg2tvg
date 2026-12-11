//! What a conversion left out of the picture or could not read. A converter
//! that is handed one adds to it and goes on, and the caller reads `errors`
//! afterwards. Without one, the converter logs each as a warning.
//!
//! Modelled on `Diagnostics` of std/tar.zig: an arena, a list of errors, and
//! a union with a payload for each kind.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diagnostics = @This();

/// Holds the list and every name and value in it. The caller frees it.
arena: Allocator,
errors: std.ArrayList(Error) = .empty,

pub const Error = union(enum) {
    /// An element the converter does not draw, with all it holds.
    unknown_element: struct {
        name: []const u8,
    },
    /// An attribute that changes the picture and that the converter does
    /// not read, such as `transform` or `clip-path`.
    dropped_attribute: struct {
        element: []const u8,
        name: []const u8,
    },
    /// A declaration of a `style` attribute that the converter does not
    /// read.
    dropped_declaration: struct {
        element: []const u8,
        property: []const u8,
    },
    /// A value that is not what its attribute takes. The attribute counts
    /// as not given.
    invalid_value: struct {
        element: []const u8,
        name: []const u8,
        value: []const u8,
    },
    /// A `use` whose `href` names no element of the document that the
    /// converter can draw in its place.
    unresolved_reference: struct {
        href: []const u8,
    },

    pub fn format(err: Error, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (err) {
            .unknown_element => |e| try writer.print("unrecognized element: {s}", .{e.name}),
            .dropped_attribute => |e| try writer.print("dropped attribute: {s} of {s}", .{ e.name, e.element }),
            .dropped_declaration => |e| try writer.print("dropped declaration: {s} in the style of {s}", .{ e.property, e.element }),
            .invalid_value => |e| try writer.print("invalid value: {s}=\"{s}\" of {s}", .{ e.name, e.value, e.element }),
            .unresolved_reference => |e| try writer.print("unresolved reference: {s}", .{e.href}),
        }
    }
};

const log = std.log.scoped(.svg2tvg);

/// Adds `err` to `diagnostics`, with its strings copied, or logs it as a
/// warning when there is none.
pub fn report(diagnostics: ?*Diagnostics, err: Error) Allocator.Error!void {
    const d = diagnostics orelse return log.warn("{f}", .{err});
    const arena = d.arena;
    const copy: Error = switch (err) {
        .unknown_element => |e| .{ .unknown_element = .{
            .name = try arena.dupe(u8, e.name),
        } },
        .dropped_attribute => |e| .{ .dropped_attribute = .{
            .element = try arena.dupe(u8, e.element),
            .name = try arena.dupe(u8, e.name),
        } },
        .dropped_declaration => |e| .{ .dropped_declaration = .{
            .element = try arena.dupe(u8, e.element),
            .property = try arena.dupe(u8, e.property),
        } },
        .invalid_value => |e| .{ .invalid_value = .{
            .element = try arena.dupe(u8, e.element),
            .name = try arena.dupe(u8, e.name),
            .value = try arena.dupe(u8, e.value),
        } },
        .unresolved_reference => |e| .{ .unresolved_reference = .{
            .href = try arena.dupe(u8, e.href),
        } },
    };
    try d.errors.append(arena, copy);
}

test "an error says what was left out" {
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: Diagnostics = .{ .arena = arena.allocator() };
    try report(&diagnostics, .{ .dropped_attribute = .{ .element = "path", .name = "transform" } });
    try testing.expectEqual(1, diagnostics.errors.items.len);
    try testing.expectFmt("dropped attribute: transform of path", "{f}", .{diagnostics.errors.items[0]});
}
