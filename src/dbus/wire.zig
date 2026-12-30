//! The D-Bus wire format. Signatures come from Zig types at compile time:
//!
//! | Zig | D-Bus |
//! |---|---|
//! | integers, `bool`, `f64` | the same basic type |
//! | `[]const u8` | string |
//! | other slices | array |
//! | structs | struct |
//! | `[]const Entry` | dictionary `a{sv}` |

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ObjectPath = struct { text: []const u8 };
pub const Signature = struct { text: []const u8 };

/// An item of a dictionary that maps strings to any values.
pub const Entry = struct { key: []const u8, value: Variant };

/// An ARGB image in network byte order.
pub const Pixmap = struct { width: i32, height: i32, bytes: Bytes };

/// Encoded as `ay`, unlike `[]const u8`, which is a string.
pub const Bytes = struct { data: []const u8 };

/// An RGBA image of a notification.
pub const Image = struct {
    width: i32,
    height: i32,
    row_size: i32,
    has_alpha: bool,
    bits_per_sample: i32,
    channels: i32,
    bytes: Bytes,
};

pub const Tooltip = struct {
    icon_name: []const u8,
    icon: []const Pixmap,
    title: []const u8,
    description: []const u8,
};

/// An item of a `com.canonical.dbusmenu` menu.
pub const MenuNode = struct {
    id: i32,
    properties: []const Entry,
    children: []const Variant,
};

pub const Variant = union(enum) {
    boolean: bool,
    int32: i32,
    uint32: u32,
    string: []const u8,
    path: ObjectPath,
    signature: Signature,
    strings: []const []const u8,
    pixmaps: []const Pixmap,
    tooltip: Tooltip,
    image: Image,
    node: MenuNode,
    /// A received value of a type that the program does not use.
    other,

    /// Finds a value in a dictionary.
    pub fn find(entries: []const Entry, key: []const u8) ?Variant {
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry.value;
        }
        return null;
    }
};

pub fn signatureOf(comptime T: type) []const u8 {
    return switch (T) {
        u8 => "y",
        bool => "b",
        i32 => "i",
        u32 => "u",
        i64 => "x",
        u64 => "t",
        f64 => "d",
        []const u8 => "s",
        ObjectPath => "o",
        Signature => "g",
        Bytes => "ay",
        Variant => "v",
        Entry => "{sv}",
        else => switch (@typeInfo(T)) {
            .pointer => |pointer| "a" ++ signatureOf(pointer.child),
            .@"struct" => "(" ++ signatureOfFields(T) ++ ")",
            else => @compileError("no D-Bus type for " ++ @typeName(T)),
        },
    };
}

/// The signature of a message body, given as a tuple or a struct.
pub fn signatureOfFields(comptime T: type) []const u8 {
    comptime var result: []const u8 = "";
    inline for (@typeInfo(T).@"struct".field_types) |Field| {
        result = result ++ comptime signatureOf(Field);
    }
    return result;
}

fn alignmentOf(signature_start: u8) usize {
    return switch (signature_start) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'x', 't', 'd', '(', '{' => 8,
        else => 4,
    };
}

pub const Encoder = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(encoder: *Encoder) void {
        encoder.bytes.deinit(encoder.gpa);
    }

    pub fn pad(encoder: *Encoder, alignment: usize) Allocator.Error!void {
        const len = std.mem.alignForward(usize, encoder.bytes.items.len, alignment);
        try encoder.bytes.appendNTimes(encoder.gpa, 0, len - encoder.bytes.items.len);
    }

    pub fn writeFields(encoder: *Encoder, value: anytype) Allocator.Error!void {
        inline for (comptime std.meta.fieldNames(@TypeOf(value))) |name| {
            const field = @field(value, name);
            try encoder.write(@TypeOf(field), field);
        }
    }

    pub fn write(encoder: *Encoder, comptime T: type, value: T) Allocator.Error!void {
        try encoder.pad(alignmentOf(comptime signatureOf(T)[0]));
        switch (T) {
            u8, i32, u32, i64, u64 => try encoder.writeInt(T, value),
            bool => try encoder.writeInt(u32, @intFromBool(value)),
            f64 => try encoder.writeInt(u64, @bitCast(value)),
            []const u8 => {
                try encoder.writeInt(u32, @intCast(value.len));
                try encoder.writeTerminated(value);
            },
            ObjectPath => try encoder.write([]const u8, value.text),
            Signature => {
                try encoder.writeInt(u8, @intCast(value.text.len));
                try encoder.writeTerminated(value.text);
            },
            Bytes => {
                try encoder.writeInt(u32, @intCast(value.data.len));
                try encoder.bytes.appendSlice(encoder.gpa, value.data);
            },
            Variant => try encoder.writeVariant(value),
            else => switch (@typeInfo(T)) {
                .pointer => |pointer| try encoder.writeArray(pointer.child, value),
                .@"struct" => try encoder.writeFields(value),
                else => comptime unreachable,
            },
        }
    }

    fn writeInt(encoder: *Encoder, comptime T: type, value: T) Allocator.Error!void {
        var buffer: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buffer, value, .little);
        try encoder.bytes.appendSlice(encoder.gpa, &buffer);
    }

    fn writeTerminated(encoder: *Encoder, text: []const u8) Allocator.Error!void {
        try encoder.bytes.appendSlice(encoder.gpa, text);
        try encoder.bytes.append(encoder.gpa, 0);
    }

    fn writeVariant(encoder: *Encoder, value: Variant) Allocator.Error!void {
        switch (value) {
            .other => unreachable, // Only for received values.
            inline else => |payload| {
                const T = @TypeOf(payload);
                try encoder.write(Signature, .{ .text = comptime signatureOf(T) });
                try encoder.write(T, payload);
            },
        }
    }

    fn writeArray(encoder: *Encoder, comptime Item: type, items: []const Item) Allocator.Error!void {
        const len_position = encoder.bytes.items.len;
        try encoder.writeInt(u32, 0);
        // The length does not count this padding.
        try encoder.pad(alignmentOf(comptime signatureOf(Item)[0]));
        const start = encoder.bytes.items.len;
        for (items) |item| try encoder.write(Item, item);
        const len: u32 = @intCast(encoder.bytes.items.len - start);
        std.mem.writeInt(u32, encoder.bytes.items[len_position..][0..4], len, .little);
    }
};

/// Reads received values. Texts point into `bytes`, arrays into the arena.
pub const Decoder = struct {
    arena: Allocator,
    bytes: []const u8,
    position: usize = 0,
    endian: std.builtin.Endian,

    pub const Error = error{InvalidMessage} || Allocator.Error;

    /// Variants can contain variants. The limit protects the stack.
    const max_depth = 32;

    pub fn readFields(decoder: *Decoder, comptime T: type) Error!T {
        return decoder.readStruct(T, 0);
    }

    pub fn read(decoder: *Decoder, comptime T: type) Error!T {
        return decoder.readDeep(T, 0);
    }

    fn readStruct(decoder: *Decoder, comptime T: type, depth: usize) Error!T {
        var result: T = undefined;
        inline for (comptime std.meta.fieldNames(T)) |name| {
            @field(result, name) = try decoder.readDeep(@FieldType(T, name), depth);
        }
        return result;
    }

    fn readDeep(decoder: *Decoder, comptime T: type, depth: usize) Error!T {
        try decoder.skipPadding(alignmentOf(comptime signatureOf(T)[0]));
        switch (T) {
            u8, i32, u32, i64, u64 => return decoder.readInt(T),
            bool => return switch (try decoder.readInt(u32)) {
                0 => false,
                1 => true,
                else => error.InvalidMessage,
            },
            f64 => return @bitCast(try decoder.readInt(u64)),
            []const u8 => return decoder.readTerminated(try decoder.readInt(u32)),
            ObjectPath => return .{ .text = try decoder.readDeep([]const u8, depth) },
            Signature => return .{ .text = try decoder.readTerminated(try decoder.readInt(u8)) },
            Bytes => return .{ .data = try decoder.take(try decoder.readInt(u32)) },
            Variant => return decoder.readVariant(depth),
            else => switch (@typeInfo(T)) {
                .pointer => |pointer| {
                    const Item = pointer.child;
                    const end = try decoder.arrayEnd(comptime signatureOf(Item)[0]);
                    var items: std.ArrayList(Item) = .empty;
                    while (decoder.position < end) {
                        try items.append(decoder.arena, try decoder.readDeep(Item, depth));
                    }
                    if (decoder.position != end) return error.InvalidMessage;
                    return items.items;
                },
                .@"struct" => return decoder.readStruct(T, depth),
                else => comptime unreachable,
            },
        }
    }

    fn readVariant(decoder: *Decoder, depth: usize) Error!Variant {
        if (depth == max_depth) return error.InvalidMessage;
        const signature = (try decoder.readDeep(Signature, depth)).text;
        if (signature.len == 0) return error.InvalidMessage;
        if (signature.len == 1) switch (signature[0]) {
            'b' => return .{ .boolean = try decoder.readDeep(bool, depth) },
            'i' => return .{ .int32 = try decoder.readDeep(i32, depth) },
            'u' => return .{ .uint32 = try decoder.readDeep(u32, depth) },
            's' => return .{ .string = try decoder.readDeep([]const u8, depth) },
            'o' => return .{ .path = try decoder.readDeep(ObjectPath, depth) },
            'g' => return .{ .signature = try decoder.readDeep(Signature, depth) },
            // Some portals wrap a value twice. Only the inner one matters.
            'v' => return decoder.readVariant(depth + 1),
            else => {},
        };
        var rest = signature;
        try decoder.skip(&rest, depth + 1);
        if (rest.len != 0) return error.InvalidMessage;
        return .other;
    }

    /// Skips a value of the first type in `signature` and removes that type.
    fn skip(decoder: *Decoder, signature: *[]const u8, depth: usize) Error!void {
        if (signature.len == 0 or depth >= max_depth) return error.InvalidMessage;
        const kind = signature.*[0];
        try decoder.skipPadding(alignmentOf(kind));
        switch (kind) {
            'a' => {
                if (signature.len < 2) return error.InvalidMessage;
                const end = try decoder.arrayEnd(signature.*[1]);
                decoder.position = end;
                signature.* = signature.*[1..];
                try skipType(signature, depth + 1);
                return;
            },
            '(', '{' => {
                const close: u8 = if (kind == '(') ')' else '}';
                signature.* = signature.*[1..];
                while (signature.len > 0 and signature.*[0] != close) {
                    try decoder.skip(signature, depth + 1);
                }
                if (signature.len == 0) return error.InvalidMessage;
            },
            'y' => _ = try decoder.take(1),
            'n', 'q' => _ = try decoder.take(2),
            'b', 'i', 'u', 'h' => _ = try decoder.take(4),
            'x', 't', 'd' => _ = try decoder.take(8),
            's', 'o' => _ = try decoder.readDeep([]const u8, depth),
            'g' => _ = try decoder.readDeep(Signature, depth),
            'v' => _ = try decoder.readVariant(depth + 1),
            else => return error.InvalidMessage,
        }
        signature.* = signature.*[1..];
    }

    /// Removes the first type from a signature.
    fn skipType(signature: *[]const u8, depth: usize) Error!void {
        if (signature.len == 0 or depth >= max_depth) return error.InvalidMessage;
        const kind = signature.*[0];
        signature.* = signature.*[1..];
        switch (kind) {
            'a' => try skipType(signature, depth + 1),
            '(', '{' => {
                const close: u8 = if (kind == '(') ')' else '}';
                while (signature.len > 0 and signature.*[0] != close) try skipType(signature, depth + 1);
                if (signature.len == 0) return error.InvalidMessage;
                signature.* = signature.*[1..];
            },
            else => {},
        }
    }

    fn arrayEnd(decoder: *Decoder, item_kind: u8) Error!usize {
        const len = try decoder.readInt(u32);
        try decoder.skipPadding(alignmentOf(item_kind));
        if (len > decoder.bytes.len - decoder.position) return error.InvalidMessage;
        return decoder.position + len;
    }

    fn skipPadding(decoder: *Decoder, alignment: usize) Error!void {
        const position = std.mem.alignForward(usize, decoder.position, alignment);
        if (position > decoder.bytes.len) return error.InvalidMessage;
        decoder.position = position;
    }

    fn take(decoder: *Decoder, len: usize) Error![]const u8 {
        if (len > decoder.bytes.len - decoder.position) return error.InvalidMessage;
        defer decoder.position += len;
        return decoder.bytes[decoder.position..][0..len];
    }

    fn readInt(decoder: *Decoder, comptime T: type) Error!T {
        const bytes = try decoder.take(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], decoder.endian);
    }

    fn readTerminated(decoder: *Decoder, len: usize) Error![]const u8 {
        const text = try decoder.take(len);
        if ((try decoder.take(1))[0] != 0) return error.InvalidMessage;
        return text;
    }
};

const testing = std.testing;

test "signatures follow the types" {
    try testing.expectEqualStrings("su", comptime signatureOfFields(struct { []const u8, u32 }));
    try testing.expectEqualStrings("a{sv}", comptime signatureOf([]const Entry));
    try testing.expectEqualStrings("a(iiay)", comptime signatureOf([]const Pixmap));
    try testing.expectEqualStrings("(sa(iiay)ss)", comptime signatureOf(Tooltip));
    try testing.expectEqualStrings("(iiibiiay)", comptime signatureOf(Image));
    try testing.expectEqualStrings("(ia{sv}av)", comptime signatureOf(MenuNode));
}

test "known bytes" {
    var encoder: Encoder = .{ .gpa = testing.allocator };
    defer encoder.deinit();
    try encoder.writeFields(.{ @as(u8, 7), @as([]const u8, "ab"), @as([]const u64, &.{1}) });
    try testing.expectEqualSlices(u8, "\x07\x00\x00\x00" ++ "\x02\x00\x00\x00ab\x00\x00" ++
        "\x08\x00\x00\x00" ++ "\x01\x00\x00\x00\x00\x00\x00\x00", encoder.bytes.items);
}

test "values survive encoding" {
    const Body = struct { []const u8, []const Entry, bool, f64, []const i32 };
    const body: Body = .{
        "text",
        &.{
            .{ .key = "a", .value = .{ .uint32 = 5 } },
            .{ .key = "b", .value = .{ .strings = &.{ "x", "y" } } },
            .{ .key = "c", .value = .{ .tooltip = .{
                .icon_name = "",
                .icon = &.{.{ .width = 1, .height = 1, .bytes = .{ .data = "1234" } }},
                .title = "t",
                .description = "",
            } } },
            .{ .key = "d", .value = .{ .path = .{ .text = "/d" } } },
        },
        true,
        -1.5,
        &.{ 1, -2 },
    };
    var encoder: Encoder = .{ .gpa = testing.allocator };
    defer encoder.deinit();
    try encoder.writeFields(body);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var decoder: Decoder = .{ .arena = arena.allocator(), .bytes = encoder.bytes.items, .endian = .little };
    const text, const entries, const boolean, const float, const numbers = try decoder.readFields(Body);
    try testing.expectEqualStrings("text", text);
    try testing.expectEqual(5, Variant.find(entries, "a").?.uint32);
    // Values of unused types are skipped, and the next one is still found.
    try testing.expect(Variant.find(entries, "b").? == .other);
    try testing.expect(Variant.find(entries, "c").? == .other);
    try testing.expectEqualStrings("/d", Variant.find(entries, "d").?.path.text);
    try testing.expect(Variant.find(entries, "e") == null);
    try testing.expect(boolean);
    try testing.expectEqual(-1.5, float);
    try testing.expectEqualSlices(i32, &.{ 1, -2 }, numbers);
    try testing.expectEqual(encoder.bytes.items.len, decoder.position);

    // Any shorter message is an error and not a crash.
    for (0..encoder.bytes.items.len) |len| {
        var short: Decoder = .{ .arena = arena.allocator(), .bytes = encoder.bytes.items[0..len], .endian = .little };
        try testing.expectError(error.InvalidMessage, short.readFields(Body));
    }
}

test "deeply nested variants are rejected" {
    const nested: [100_000][3]u8 = @splat("\x01v\x00".*);
    var decoder: Decoder = .{ .arena = testing.allocator, .bytes = @ptrCast(&nested), .endian = .little };
    try testing.expectError(error.InvalidMessage, decoder.read(Variant));

    var twice: Decoder = .{ .arena = testing.allocator, .bytes = "\x01v\x00\x01u\x00\x00\x00\x02\x00\x00\x00", .endian = .little };
    // Padding depends on the position: the number starts at byte 8.
    try testing.expectEqual(2, (try twice.read(Variant)).uint32);
}
