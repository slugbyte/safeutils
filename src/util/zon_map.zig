//! Parse a ZON struct literal whose field names are data, not a fixed schema,
//! e.g. `.{ .trash = .{ ... }, .move = .{ ... } }`.
//!
//! `std.zon.parse` only parses into types with known fields, so this walks the
//! top level by hand and hands each value to `std.zon.parse.fromZoir`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;

pub const Error = error{ OutOfMemory, ParseZon };

pub fn Entry(comptime T: type) type {
    return struct {
        name: []const u8,
        value: T,
    };
}

pub const Options = struct {
    /// scratch allocations, freed before returning
    gpa: Allocator,
    /// the result and `error_message` are allocated here
    arena: Allocator,
    source: [:0]const u8,
    /// path shown in error messages
    path: []const u8,
    /// when set, the map is the value of this field of the root struct, and
    /// any other root field is an error. a missing field is an empty map.
    root_field: ?[]const u8 = null,
    /// on error.ParseZon, set to "path:line:col: error: msg" lines
    error_message: *[]const u8,
};

pub fn parse(comptime T: type, options: Options) Error![]Entry(T) {
    const arena = options.arena;
    var diagnostics: std.zon.parse.Diagnostics = undefined;

    // let std report syntax errors and a non-struct root with its usual messages
    _ = std.zon.parse.fromSlice(struct {}, .{
        .gpa = options.gpa,
        .arena = arena,
        .source = options.source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            options.error_message.* = try std.fmt.allocPrint(arena, "{f}", .{diagnostics.fmt(options.path)});
            return error.ParseZon;
        },
    };

    var ast = try Ast.parse(options.gpa, options.source, .{ .mode = .zon });
    defer ast.deinit(options.gpa);
    var zoir = try std.zig.ZonGen.generate(options.gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(options.gpa);

    var map_node: Zoir.Node.Index = .root;
    if (options.root_field) |root_field| {
        var found: ?Zoir.Node.Index = null;
        switch (Zoir.Node.Index.root.get(&zoir)) {
            .empty_literal => {},
            .struct_literal => |root| for (root.names, 0..) |name_index, i| {
                const name = name_index.get(&zoir);
                const value_node = root.vals.at(@intCast(i));
                if (std.mem.eql(u8, name, root_field)) {
                    found = value_node;
                } else {
                    return fail(options, &ast, fieldNameToken(&ast, &zoir, value_node), "unknown field '{s}', expected '{s}'", .{ name, root_field });
                }
            },
            else => return fail(options, &ast, nodeToken(&ast, &zoir, .root), "expected a struct", .{}),
        }
        map_node = found orelse return &.{};
    }

    var result: std.ArrayList(Entry(T)) = .empty;
    switch (map_node.get(&zoir)) {
        .empty_literal => {},
        .struct_literal => |map| for (map.names, 0..) |name_index, i| {
            const value_node = map.vals.at(@intCast(i));
            const value = std.zon.parse.fromZoir(T, .{
                .arena = arena,
                .ast = &ast,
                .zoir = &zoir,
                .node = value_node,
                .diagnostics = &diagnostics,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseZon => {
                    options.error_message.* = try std.fmt.allocPrint(arena, "{f}", .{diagnostics.fmt(options.path)});
                    return error.ParseZon;
                },
            };
            try result.append(arena, .{
                .name = try arena.dupe(u8, name_index.get(&zoir)),
                .value = value,
            });
        },
        else => return fail(options, &ast, nodeToken(&ast, &zoir, map_node), "expected a struct of named entries, e.g. .{{ .name = .{{ ... }} }}", .{}),
    }
    return result.items;
}

/// write entries as `.{ .name = value, ... }`, readable by `parse` with no `root_field`
pub fn serialize(comptime T: type, entries: []const Entry(T), writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var serializer: std.zon.Serializer = .{ .writer = writer };
    var root = try serializer.beginStruct(.{});
    for (entries) |entry| {
        try root.field(entry.name, entry.value, .{});
    }
    try root.end();
    try writer.writeByte('\n');
}

fn fail(options: Options, ast: *const Ast, token: Ast.TokenIndex, comptime format: []const u8, args: anytype) Error {
    const loc = ast.tokenLocation(0, token);
    const message = try std.fmt.allocPrint(options.arena, format, args);
    options.error_message.* = try std.fmt.allocPrint(options.arena, "{s}:{d}:{d}: error: {s}", .{
        options.path,
        loc.line + 1,
        loc.column + 1,
        message,
    });
    return error.ParseZon;
}

fn nodeToken(ast: *const Ast, zoir: *const Zoir, node: Zoir.Node.Index) Ast.TokenIndex {
    return ast.firstToken(node.getAstNode(zoir));
}

/// the `name` token of `.name = value`, given the value node
fn fieldNameToken(ast: *const Ast, zoir: *const Zoir, value_node: Zoir.Node.Index) Ast.TokenIndex {
    const value_token = nodeToken(ast, zoir, value_node);
    return if (value_token >= 2) value_token - 2 else value_token;
}

const t = std.testing;

const TestValue = struct { n: u32 };

test "parse root map" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    const entries = try parse(TestValue, .{
        .gpa = t.allocator,
        .arena = arena_state.allocator(),
        .source = ".{ .a = .{ .n = 1 }, .@\"b-c\" = .{ .n = 2 } }",
        .path = "test.zon",
        .error_message = &message,
    });
    try t.expectEqual(@as(usize, 2), entries.len);
    try t.expectEqualStrings("a", entries[0].name);
    try t.expectEqual(@as(u32, 1), entries[0].value.n);
    try t.expectEqualStrings("b-c", entries[1].name);
}

test "serialize round trips through parse" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    try serialize(TestValue, &.{
        .{ .name = "a", .value = .{ .n = 1 } },
        .{ .name = "b-c", .value = .{ .n = 2 } },
    }, &out.writer);

    var message: []const u8 = "";
    const source = try arena.dupeSentinel(u8, out.written(), 0);
    const entries = try parse(TestValue, .{
        .gpa = t.allocator,
        .arena = arena,
        .source = source,
        .path = "test.zon",
        .error_message = &message,
    });
    try t.expectEqual(@as(usize, 2), entries.len);
    try t.expectEqualStrings("b-c", entries[1].name);
    try t.expectEqual(@as(u32, 2), entries[1].value.n);
}

test "parse nested map and reject unknown root field" {
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    var message: []const u8 = "";
    const entries = try parse(TestValue, .{
        .gpa = t.allocator,
        .arena = arena_state.allocator(),
        .source = ".{ .targets = .{ .a = .{ .n = 1 } } }",
        .path = "test.zon",
        .root_field = "targets",
        .error_message = &message,
    });
    try t.expectEqual(@as(usize, 1), entries.len);

    try t.expectError(error.ParseZon, parse(TestValue, .{
        .gpa = t.allocator,
        .arena = arena_state.allocator(),
        .source = ".{ .targetz = .{} }",
        .path = "test.zon",
        .root_field = "targets",
        .error_message = &message,
    }));
    try t.expectEqualStrings("test.zon:1:5: error: unknown field 'targetz', expected 'targets'", message);
}
