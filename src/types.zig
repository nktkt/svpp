//! Type system for SystemVerilog++.
const std = @import("std");
const ast = @import("ast.zig");

pub const Type = struct {
    kind: Kind,

    pub const Kind = union(enum) {
        unknown,
        void_,
        bool_,
        int_,
        uint_,
        longint_,
        byte_,
        real_,
        string_,
        bit_,
        logic_,
        wire_,
        reg_,
        vector: Vector,
        array: Array,
        @"struct": *StructInfo,
        @"enum": *EnumInfo,
        variant: *VariantInfo,
        optional: *Type,
        named: ast.StrId, // unresolved
        generic_param: ast.StrId,
        type_param,
    };

    pub const Vector = struct {
        elem: *Type,
        msb: i64,
        lsb: i64,
        signed: bool = false,

        pub fn width(self: Vector) u32 {
            const w: i64 = if (self.msb >= self.lsb) self.msb - self.lsb + 1 else self.lsb - self.msb + 1;
            return @intCast(w);
        }
    };

    pub const Array = struct { elem: *Type, size: u32 };
};

pub const StructInfo = struct {
    name: ast.StrId,
    is_packed: bool,
    fields: []FieldInfo,
};

pub const FieldInfo = struct { name: ast.StrId, ty: *Type };

pub const EnumInfo = struct {
    name: ast.StrId,
    base: *Type,
    members: []EnumMemberInfo,
};

pub const EnumMemberInfo = struct { name: ast.StrId, value: i64 };

pub const VariantInfo = struct {
    name: ast.StrId,
    cases: []VariantCaseInfo,
    tag_width: u32,
    payload_width: u32,
};

pub const VariantCaseInfo = struct {
    name: ast.StrId,
    tag: u32,
    fields: []VariantFieldInfo,
    is_named: bool,
};

pub const VariantFieldInfo = struct {
    name: ?ast.StrId,
    ty: *Type,
    width: u32,
    offset: u32,
};

pub fn typeWidth(t: *const Type) u32 {
    return switch (t.kind) {
        .bool_, .bit_, .logic_, .wire_, .reg_ => 1,
        .byte_ => 8,
        .int_, .uint_ => 32,
        .longint_ => 64,
        .real_ => 64,
        .string_ => 0,
        .void_, .unknown, .named, .generic_param, .type_param => 0,
        .vector => |v| v.width(),
        .array => |a| typeWidth(a.elem) * a.size,
        .@"struct" => |s| blk: {
            if (!s.is_packed) break :blk 0;
            var w: u32 = 0;
            for (s.fields) |f| w += typeWidth(f.ty);
            break :blk w;
        },
        .@"enum" => |e| typeWidth(e.base),
        .variant => |v| v.tag_width + v.payload_width,
        .optional => |inner| 1 + typeWidth(inner),
    };
}

pub fn isInteger(t: *const Type) bool {
    return switch (t.kind) {
        .int_, .uint_, .longint_, .byte_, .bool_, .bit_, .logic_, .wire_, .reg_, .vector => true,
        .@"enum" => true,
        else => false,
    };
}

pub fn equal(a: *const Type, b: *const Type) bool {
    if (@intFromEnum(a.kind) != @intFromEnum(b.kind)) {
        // Allow integer family compatibility
        if (isInteger(a) and isInteger(b)) return typeWidth(a) == typeWidth(b);
        return false;
    }
    return switch (a.kind) {
        .vector => |va| switch (b.kind) {
            .vector => |vb| va.msb == vb.msb and va.lsb == vb.lsb,
            else => false,
        },
        .array => |aa| switch (b.kind) {
            .array => |ab| aa.size == ab.size and equal(aa.elem, ab.elem),
            else => false,
        },
        .@"struct" => |sa| switch (b.kind) { .@"struct" => |sb| sa == sb, else => false },
        .@"enum" => |ea| switch (b.kind) { .@"enum" => |eb| ea == eb, else => false },
        .variant => |va| switch (b.kind) { .variant => |vb| va == vb, else => false },
        .optional => |ia| switch (b.kind) { .optional => |ib| equal(ia, ib), else => false },
        else => true,
    };
}

pub fn formatType(t: *const Type, arena: *const ast.Arena, w: *std.io.Writer) !void {
    switch (t.kind) {
        .unknown => try w.writeAll("<unknown>"),
        .void_ => try w.writeAll("void"),
        .bool_ => try w.writeAll("bool"),
        .int_ => try w.writeAll("int"),
        .uint_ => try w.writeAll("uint"),
        .longint_ => try w.writeAll("longint"),
        .byte_ => try w.writeAll("byte"),
        .real_ => try w.writeAll("real"),
        .string_ => try w.writeAll("string"),
        .bit_ => try w.writeAll("bit"),
        .logic_ => try w.writeAll("logic"),
        .wire_ => try w.writeAll("wire"),
        .reg_ => try w.writeAll("reg"),
        .vector => |v| {
            try formatType(v.elem, arena, w);
            try w.print("[{d}:{d}]", .{ v.msb, v.lsb });
        },
        .array => |a| {
            try formatType(a.elem, arena, w);
            try w.print("[{d}]", .{a.size});
        },
        .@"struct" => |s| try w.print("struct {s}", .{arena.str(s.name)}),
        .@"enum" => |e| try w.print("enum {s}", .{arena.str(e.name)}),
        .variant => |v| try w.print("variant {s}", .{arena.str(v.name)}),
        .optional => |inner| {
            try w.writeAll("optional<");
            try formatType(inner, arena, w);
            try w.writeAll(">");
        },
        .named => |n| try w.writeAll(arena.str(n)),
        .generic_param => |n| try w.writeAll(arena.str(n)),
        .type_param => try w.writeAll("type"),
    }
}

pub fn nlog2(n: u32) u32 {
    if (n <= 1) return 1;
    var v: u32 = n - 1;
    var k: u32 = 0;
    while (v > 0) : (v >>= 1) k += 1;
    return k;
}
