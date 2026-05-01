//! Tiny event-driven simulator for SystemVerilog++ testbenches.
//!
//! Supports:
//!   - module top with no ports
//!   - initial begin ... end blocks
//!   - var/let int declarations and integer arithmetic
//!   - if / while / for
//!   - $display / $write / $finish / $time
//!   - clk = !clk; #N delays via while-loop and #N statements (#N as expr-stmt)
//!
//! This is enough to demonstrate the language without being a full SV simulator.
const std = @import("std");
const ast = @import("ast.zig");
const sema_mod = @import("sema.zig");

pub const Value = union(enum) {
    int: i64,
    str: []const u8,
    boolean: bool,
    none,

    pub fn toInt(self: Value) i64 {
        return switch (self) {
            .int => |v| v,
            .boolean => |b| @as(i64, if (b) 1 else 0),
            else => 0,
        };
    }

    pub fn toBool(self: Value) bool {
        return self.toInt() != 0;
    }
};

pub const Frame = struct {
    parent: ?*Frame = null,
    vars: std.AutoHashMapUnmanaged(ast.StrId, Value) = .{},

    pub fn lookup(self: *Frame, name: ast.StrId) ?Value {
        var cur: ?*Frame = self;
        while (cur) |f| {
            if (f.vars.get(name)) |v| return v;
            cur = f.parent;
        }
        return null;
    }

    pub fn assign(self: *Frame, name: ast.StrId, v: Value, gpa: std.mem.Allocator) !void {
        var cur: ?*Frame = self;
        while (cur) |f| {
            if (f.vars.contains(name)) {
                try f.vars.put(gpa, name, v);
                return;
            }
            cur = f.parent;
        }
        try self.vars.put(gpa, name, v);
    }
};

pub const Sim = struct {
    gpa: std.mem.Allocator,
    arena: *ast.Arena,
    sema: *sema_mod.Sema,
    out: *std.io.Writer,
    finished: bool = false,
    sim_time: u64 = 0,
    rand_state: u64 = 0xdead_beef_cafe_babe,

    const Control = enum { normal, brk, cont, ret, finished };

    pub fn init(gpa: std.mem.Allocator, arena: *ast.Arena, sema: *sema_mod.Sema, out: *std.io.Writer) Sim {
        return .{ .gpa = gpa, .arena = arena, .sema = sema, .out = out };
    }

    pub fn runUnit(self: *Sim, unit: *const ast.Unit, top_name: []const u8) !void {
        const top_id = try self.arena.intern(top_name);
        var top: ?*ast.Module = null;
        for (unit.items) |it| switch (it) {
            .module => |m| if (m.name == top_id) {
                top = m;
                break;
            },
            else => {},
        };
        if (top == null) {
            try self.out.print("svpp: no module '{s}' found for simulation\n", .{top_name});
            return;
        }
        var frame: Frame = .{};
        defer frame.vars.deinit(self.gpa);
        // Run all initial blocks in declaration order
        for (top.?.body) |it| {
            if (self.finished) break;
            switch (it) {
                .initial => |b| _ = try self.execBlock(b, &frame),
                .var_decl => |vd| try self.declareVar(vd, &frame),
                else => {},
            }
        }
    }

    fn declareVar(self: *Sim, vd: ast.VarDecl, frame: *Frame) !void {
        const v: Value = if (vd.init) |e| try self.eval(e, frame) else .{ .int = 0 };
        try frame.vars.put(self.gpa, vd.name, v);
    }

    fn execBlock(self: *Sim, b: *ast.Block, parent: *Frame) anyerror!Control {
        var frame: Frame = .{ .parent = parent };
        defer frame.vars.deinit(self.gpa);
        for (b.stmts) |s| {
            const c = try self.execStmt(s, &frame);
            if (c != .normal) return c;
            if (self.finished) return .finished;
        }
        return .normal;
    }

    fn execStmt(self: *Sim, s: ast.Stmt, frame: *Frame) anyerror!Control {
        switch (s) {
            .expr => |e| _ = try self.eval(e, frame),
            .var_decl => |vd| try self.declareVar(vd, frame),
            .assign => |a| {
                const v = try self.eval(a.value, frame);
                try self.assignTarget(a.target, v, frame);
            },
            .nb_assign => |a| {
                const v = try self.eval(a.value, frame);
                try self.assignTarget(a.target, v, frame);
            },
            .if_ => |is| {
                const c = try self.eval(is.cond, frame);
                if (c.toBool()) return self.execBlock(is.then_branch, frame);
                if (is.else_branch) |eb| return self.execBlock(eb, frame);
            },
            .case_ => |cs| {
                const v = try self.eval(cs.scrutinee, frame);
                for (cs.arms) |a| {
                    for (a.values) |valex| {
                        const av = try self.eval(valex, frame);
                        if (av.toInt() == v.toInt()) {
                            return self.execBlock(a.body, frame);
                        }
                    }
                }
                if (cs.default) |d| return self.execBlock(d, frame);
            },
            .match_ => |ms| return self.execMatch(ms, frame),
            .for_ => |fs| {
                var inner: Frame = .{ .parent = frame };
                defer inner.vars.deinit(self.gpa);
                if (fs.init_decl) |vd| try self.declareVar(vd, &inner);
                if (fs.init_expr) |e| _ = try self.eval(e, &inner);
                while (true) {
                    if (fs.cond) |c| {
                        const cv = try self.eval(c, &inner);
                        if (!cv.toBool()) break;
                    }
                    const ctrl = try self.execBlock(fs.body, &inner);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (fs.step) |st| _ = try self.eval(st, &inner);
                }
            },
            .while_ => |ws| {
                while (true) {
                    const cv = try self.eval(ws.cond, frame);
                    if (!cv.toBool()) break;
                    const ctrl = try self.execBlock(ws.body, frame);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                }
            },
            .return_ => |rs| {
                _ = rs;
                return .ret;
            },
            .break_ => return .brk,
            .continue_ => return .cont,
            .skip => {},
            .block => |b| return self.execBlock(b, frame),
            .yield_ => {},
            .await_ => {},
            .delay => |d| {
                const v = try self.eval(d.amount, frame);
                self.sim_time += @intCast(@max(v.toInt(), 0));
                if (d.body) |body| return self.execStmt(body.*, frame);
            },
            .forever_ => |fs| {
                // Bounded to avoid infinite loops in this lightweight simulator.
                var iters: u32 = 0;
                while (iters < 100_000) : (iters += 1) {
                    const ctrl = try self.execBlock(fs.body, frame);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (self.finished) return .finished;
                }
            },
            .repeat_ => |rs| {
                const n = (try self.eval(rs.count, frame)).toInt();
                var i: i64 = 0;
                while (i < n) : (i += 1) {
                    const ctrl = try self.execBlock(rs.body, frame);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (self.finished) return .finished;
                }
            },
            .fork_ => |fk| {
                for (fk.branches) |b| {
                    const ctrl = try self.execBlock(b, frame);
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (self.finished) return .finished;
                }
                _ = fk.join;
            },
            .wait_ => |e| _ = try self.eval(e, frame),
            .disable_ => {},
            .assert_ => |as| {
                const v = try self.eval(as.cond, frame);
                if (!v.toBool()) {
                    try self.out.writeAll("[ASSERT] ");
                    if (as.msg) |m| {
                        // If msg is a $-call, dispatch to systemDisplay using its args.
                        if (m.kind == .call and m.kind.call.callee.kind == .ident) {
                            const cname = self.arena.str(m.kind.call.callee.kind.ident);
                            if (cname.len > 0 and cname[0] == '$') {
                                try self.systemDisplay(m.kind.call.args, frame, true);
                            } else {
                                _ = try self.eval(m, frame);
                                try self.out.writeByte('\n');
                            }
                        } else {
                            const mv = try self.eval(m, frame);
                            switch (mv) {
                                .str => |ss| try self.out.writeAll(ss),
                                else => try self.out.print("{d}", .{mv.toInt()}),
                            }
                            try self.out.writeByte('\n');
                        }
                    } else try self.out.writeAll("assertion failed\n");
                    if (as.severity == .fatal) {
                        self.finished = true;
                        return .finished;
                    }
                }
            },
        }
        return .normal;
    }

    fn execMatch(self: *Sim, ms: ast.MatchStmt, parent: *Frame) anyerror!Control {
        const v = try self.eval(ms.scrutinee, parent);
        for (ms.arms) |a| {
            var inner: Frame = .{ .parent = parent };
            defer inner.vars.deinit(self.gpa);
            const matched = try self.matchPattern(a.pattern, v, &inner);
            if (matched) {
                return switch (a.body) {
                    .block => |b| self.execBlock(b, &inner),
                    .expr => |e| blk: {
                        _ = try self.eval(e, &inner);
                        break :blk .normal;
                    },
                    .stmt => |st| self.execStmt(st.*, &inner),
                };
            }
        }
        return .normal;
    }

    fn matchPattern(self: *Sim, p: *ast.Pattern, v: Value, frame: *Frame) !bool {
        return switch (p.kind) {
            .wildcard => true,
            .binding => |n| blk: {
                try frame.vars.put(self.gpa, n, v);
                break :blk true;
            },
            .int_lit => |il| v.toInt() == il,
            .variant => |vp| blk: {
                const last_name = self.arena.str(vp.path[vp.path.len - 1]);
                if (std.mem.eql(u8, last_name, "Some")) {
                    if (v == .none) break :blk false;
                    if (vp.fields.len > 0) {
                        break :blk try self.matchPattern(vp.fields[0].pattern, v, frame);
                    }
                    break :blk true;
                }
                if (std.mem.eql(u8, last_name, "None")) break :blk v == .none;
                // Generic variant: we don't track tags at runtime — match optimistically.
                break :blk true;
            },
            .tuple => true,
        };
    }

    fn assignTarget(self: *Sim, t: *ast.Expr, v: Value, frame: *Frame) !void {
        switch (t.kind) {
            .ident => |n| try frame.assign(n, v, self.gpa),
            else => {},
        }
    }

    pub fn eval(self: *Sim, e: *ast.Expr, frame: *Frame) anyerror!Value {
        return switch (e.kind) {
            .int_lit => |il| .{ .int = @intCast(il.value) },
            .sized_lit => |sl| .{ .int = @intCast(sl.value) },
            .real_lit => |r| .{ .int = @intFromFloat(r) },
            .string_lit => |id| .{ .str = self.arena.str(id) },
            .char_lit => |c| .{ .int = c },
            .bool_lit => |b| .{ .boolean = b },
            .unsized_fill => |k| .{ .int = if (k == .one) -1 else 0 },
            .ident => |n| blk: {
                if (frame.lookup(n)) |val| break :blk val;
                const text = self.arena.str(n);
                if (text.len > 0 and text[0] == '$') {
                    if (std.mem.eql(u8, text, "$time")) break :blk .{ .int = @intCast(self.sim_time) };
                    if (std.mem.eql(u8, text, "$random") or std.mem.eql(u8, text, "$urandom")) {
                        self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                        break :blk .{ .int = @intCast(@as(u32, @truncate(self.rand_state >> 32))) };
                    }
                    break :blk .{ .int = 0 };
                }
                if (self.sema.global.symbols.get(n)) |sym| {
                    switch (sym.kind) {
                        .parameter => |ps| if (ps.value) |val| break :blk .{ .int = val },
                        .enum_member => |em| break :blk .{ .int = em.value },
                        else => {},
                    }
                }
                break :blk .{ .int = 0 };
            },
            .path => |p| blk: {
                if (p.len >= 2) {
                    if (self.sema.enums.get(p[0])) |einfo| {
                        for (einfo.members) |m| if (m.name == p[1]) break :blk .{ .int = m.value };
                    }
                }
                break :blk .{ .int = 0 };
            },
            .binary => |b| {
                const l = try self.eval(b.lhs, frame);
                const r = try self.eval(b.rhs, frame);
                const li = l.toInt();
                const ri = r.toInt();
                return switch (b.op) {
                    .add => .{ .int = li + ri },
                    .sub => .{ .int = li - ri },
                    .mul => .{ .int = li * ri },
                    .div => .{ .int = if (ri == 0) 0 else @divTrunc(li, ri) },
                    .mod => .{ .int = if (ri == 0) 0 else @rem(li, ri) },
                    .band => .{ .int = li & ri },
                    .bor => .{ .int = li | ri },
                    .bxor => .{ .int = li ^ ri },
                    .shl, .ashl => .{ .int = li << @as(u6, @intCast(@min(ri, 63))) },
                    .shr, .ashr => .{ .int = li >> @as(u6, @intCast(@min(ri, 63))) },
                    .eq => .{ .boolean = li == ri },
                    .neq => .{ .boolean = li != ri },
                    .lt => .{ .boolean = li < ri },
                    .gt => .{ .boolean = li > ri },
                    .le => .{ .boolean = li <= ri },
                    .ge => .{ .boolean = li >= ri },
                    .land => .{ .boolean = (li != 0) and (ri != 0) },
                    .lor => .{ .boolean = (li != 0) or (ri != 0) },
                    .pow => blk: {
                        var acc: i64 = 1;
                        var k: i64 = 0;
                        while (k < ri) : (k += 1) acc *= li;
                        break :blk .{ .int = acc };
                    },
                    .impl => .{ .boolean = (li == 0) or (ri != 0) },
                };
            },
            .unary => |u| {
                const v = try self.eval(u.operand, frame);
                const i = v.toInt();
                return switch (u.op) {
                    .plus => .{ .int = i },
                    .minus => .{ .int = -i },
                    .lnot => .{ .boolean = i == 0 },
                    .bnot => .{ .int = ~i },
                    .redand => .{ .int = if (i == -1) 1 else 0 },
                    .redor => .{ .int = if (i != 0) 1 else 0 },
                    .redxor => blk: {
                        var x: u64 = @bitCast(i);
                        var p: u64 = 0;
                        while (x != 0) : (x >>= 1) p ^= (x & 1);
                        break :blk .{ .int = @intCast(p) };
                    },
                };
            },
            .call => |c| try self.evalCall(c, frame),
            .cond => |co| {
                const cond = try self.eval(co.cond, frame);
                return if (cond.toBool()) self.eval(co.then_e, frame) else self.eval(co.else_e, frame);
            },
            .coalesce => |co| blk: {
                const lhs = try self.eval(co.lhs, frame);
                if (lhs == .none) break :blk try self.eval(co.rhs, frame);
                break :blk lhs;
            },
            .paren => |p| try self.eval(p, frame),
            .some => |inner| try self.eval(inner, frame),
            .none => Value.none,
            .index, .slice, .field, .qfield, .pipe, .cast, .concat, .repl, .struct_lit, .array_lit, .variant_lit, .match => .{ .int = 0 },
        };
    }

    fn evalCall(self: *Sim, c: ast.Call, frame: *Frame) anyerror!Value {
        // Special-case system tasks
        if (c.callee.kind == .ident) {
            const name = self.arena.str(c.callee.kind.ident);
            if ((std.mem.eql(u8, name, "__svpp_assign") or std.mem.eql(u8, name, "__svpp_nbassign")) and c.args.len == 2) {
                const v = try self.eval(c.args[1], frame);
                try self.assignTarget(c.args[0], v, frame);
                return v;
            }
            if (std.mem.eql(u8, name, "$display") or std.mem.eql(u8, name, "$write")) {
                try self.systemDisplay(c.args, frame, std.mem.eql(u8, name, "$display"));
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$finish") or std.mem.eql(u8, name, "$stop")) {
                self.finished = true;
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$time")) {
                return .{ .int = @intCast(self.sim_time) };
            }
            if (std.mem.eql(u8, name, "$clog2") and c.args.len == 1) {
                const v = (try self.eval(c.args[0], frame)).toInt();
                if (v <= 1) return .{ .int = 0 };
                var x: u64 = @intCast(v - 1);
                var k: i64 = 0;
                while (x > 0) : (x >>= 1) k += 1;
                return .{ .int = k };
            }
            if (std.mem.eql(u8, name, "$bits") and c.args.len == 1) {
                // Approximate: 32 unless it's a sized literal we can inspect.
                if (c.args[0].kind == .sized_lit) return .{ .int = @intCast(c.args[0].kind.sized_lit.width) };
                return .{ .int = 32 };
            }
            if ((std.mem.eql(u8, name, "$signed") or std.mem.eql(u8, name, "$unsigned")) and c.args.len == 1) {
                return self.eval(c.args[0], frame);
            }
            if (std.mem.eql(u8, name, "$countones") and c.args.len == 1) {
                const v = (try self.eval(c.args[0], frame)).toInt();
                var x: u64 = @bitCast(v);
                var k: i64 = 0;
                while (x != 0) : (x &= x - 1) k += 1;
                return .{ .int = k };
            }
            if (std.mem.eql(u8, name, "$isunknown")) {
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$random") or std.mem.eql(u8, name, "$urandom")) {
                self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                return .{ .int = @intCast(@as(u32, @truncate(self.rand_state >> 32))) };
            }
            if (std.mem.eql(u8, name, "$urandom_range") and c.args.len >= 1) {
                self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                const r = @as(u32, @truncate(self.rand_state >> 32));
                if (c.args.len == 1) {
                    const hi = (try self.eval(c.args[0], frame)).toInt();
                    const span: u64 = if (hi >= 0) @intCast(hi + 1) else 1;
                    return .{ .int = @intCast(@as(u64, r) % span) };
                }
                const lo = (try self.eval(c.args[0], frame)).toInt();
                const hi = (try self.eval(c.args[1], frame)).toInt();
                const span: u64 = if (hi >= lo) @intCast(hi - lo + 1) else 1;
                return .{ .int = @intCast(@as(i64, lo) + @as(i64, @intCast(@as(u64, r) % span))) };
            }
            if (std.mem.eql(u8, name, "$dumpfile") or std.mem.eql(u8, name, "$dumpvars") or std.mem.eql(u8, name, "$dumpall") or std.mem.eql(u8, name, "$dumpoff") or std.mem.eql(u8, name, "$dumpon")) {
                // Handled by the multi-module simulator; benign no-op here.
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$monitor") or std.mem.eql(u8, name, "$strobe")) {
                try self.systemDisplay(c.args, frame, true);
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$error") or std.mem.eql(u8, name, "$warning") or std.mem.eql(u8, name, "$info") or std.mem.eql(u8, name, "$fatal")) {
                try self.out.print("[{s}] ", .{name[1..]});
                try self.systemDisplay(c.args, frame, true);
                if (std.mem.eql(u8, name, "$fatal")) self.finished = true;
                return .{ .int = 0 };
            }
            // user fn
            if (self.sema.fns.get(c.callee.kind.ident)) |fdecl| {
                return self.callUserFn(fdecl, c.args, frame);
            }
        }
        // Unknown call
        return .{ .int = 0 };
    }

    fn callUserFn(self: *Sim, f: *ast.FnDecl, args: []const *ast.Expr, frame: *Frame) anyerror!Value {
        var inner: Frame = .{ .parent = null };
        defer inner.vars.deinit(self.gpa);
        const n = @min(args.len, f.params.len);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const v = try self.eval(args[i], frame);
            try inner.vars.put(self.gpa, f.params[i].name, v);
        }
        // Return value: last "return X;" we observe — captured via a special "$retval" slot
        const retslot = try self.arena.intern("$retval");
        try inner.vars.put(self.gpa, retslot, .{ .int = 0 });
        for (f.body.stmts) |s| {
            const ctrl = try self.execStmtForFn(s, &inner, retslot);
            if (ctrl == .ret) break;
            if (self.finished) break;
        }
        if (inner.vars.get(retslot)) |v| return v;
        return .{ .int = 0 };
    }

    fn execStmtForFn(self: *Sim, s: ast.Stmt, frame: *Frame, retslot: ast.StrId) anyerror!Control {
        if (s == .return_) {
            if (s.return_.value) |e| {
                const v = try self.eval(e, frame);
                try frame.vars.put(self.gpa, retslot, v);
            }
            return .ret;
        }
        return self.execStmt(s, frame);
    }

    fn systemDisplay(self: *Sim, args: []const *ast.Expr, frame: *Frame, newline: bool) !void {
        if (args.len == 0) {
            if (newline) try self.out.writeAll("\n");
            return;
        }
        const fmt_v = try self.eval(args[0], frame);
        const fmt: []const u8 = switch (fmt_v) {
            .str => |s| s,
            else => "",
        };
        var arg_idx: usize = 1;
        var i: usize = 0;
        while (i < fmt.len) {
            const c = fmt[i];
            if (c == '%' and i + 1 < fmt.len) {
                // Skip an optional width specifier like `%0d`, `%4h`.
                var j: usize = i + 1;
                while (j < fmt.len and fmt[j] >= '0' and fmt[j] <= '9') j += 1;
                if (j >= fmt.len) {
                    try self.out.writeByte('%');
                    i += 1;
                    continue;
                }
                const spec = fmt[j];
                i = j + 1;
                if (arg_idx < args.len) {
                    const v = try self.eval(args[arg_idx], frame);
                    arg_idx += 1;
                    switch (spec) {
                        'd', 'D' => try self.out.print("{d}", .{v.toInt()}),
                        'b', 'B' => try self.out.print("{b}", .{@as(u64, @bitCast(v.toInt()))}),
                        'h', 'H', 'x', 'X' => try self.out.print("{x}", .{@as(u64, @bitCast(v.toInt()))}),
                        'o', 'O' => try self.out.print("{o}", .{@as(u64, @bitCast(v.toInt()))}),
                        's', 'S' => switch (v) {
                            .str => |s| try self.out.writeAll(s),
                            else => try self.out.print("{d}", .{v.toInt()}),
                        },
                        'c' => try self.out.print("{c}", .{@as(u8, @intCast(v.toInt() & 0xff))}),
                        '%' => try self.out.writeByte('%'),
                        else => try self.out.print("%{c}", .{spec}),
                    }
                }
            } else if (c == '\\' and i + 1 < fmt.len) {
                const esc = fmt[i + 1];
                i += 2;
                switch (esc) {
                    'n' => try self.out.writeByte('\n'),
                    't' => try self.out.writeByte('\t'),
                    'r' => try self.out.writeByte('\r'),
                    '\\' => try self.out.writeByte('\\'),
                    '"' => try self.out.writeByte('"'),
                    else => try self.out.writeByte(esc),
                }
            } else {
                try self.out.writeByte(c);
                i += 1;
            }
        }
        // Any remaining args are appended space-separated
        while (arg_idx < args.len) : (arg_idx += 1) {
            const v = try self.eval(args[arg_idx], frame);
            try self.out.writeByte(' ');
            switch (v) {
                .str => |s| try self.out.writeAll(s),
                else => try self.out.print("{d}", .{v.toInt()}),
            }
        }
        if (newline) try self.out.writeAll("\n");
    }
};
