//! Recursive descent parser for SystemVerilog++.
const std = @import("std");
const source = @import("source.zig");
const diag = @import("diag.zig");
const tok = @import("token.zig");
const ast = @import("ast.zig");

pub const Parser = struct {
    arena: *ast.Arena,
    src: []const u8,
    toks: []const tok.Token,
    pos: usize = 0,
    diags: *diag.Engine,
    file: source.FileId,
    /// When true, `<=` at the relational level is NOT consumed as binary `le`,
    /// so the surrounding parser can treat it as a non-blocking assignment.
    stmt_lhs_mode: bool = false,
    /// When true, `>`/`>=`/`>>` are NOT consumed as relational/shift operators —
    /// they belong to the closing `>` of an enclosing generic argument list.
    in_type_args: bool = false,

    pub fn init(
        arena: *ast.Arena,
        file: source.FileId,
        src: []const u8,
        toks: []const tok.Token,
        diags: *diag.Engine,
    ) Parser {
        return .{ .arena = arena, .src = src, .toks = toks, .diags = diags, .file = file };
    }

    fn peek(self: *Parser, off: usize) tok.Token {
        const i = self.pos + off;
        return if (i < self.toks.len) self.toks[i] else self.toks[self.toks.len - 1];
    }

    fn cur(self: *Parser) tok.Token {
        return self.peek(0);
    }

    fn advance(self: *Parser) tok.Token {
        const t = self.cur();
        if (self.pos < self.toks.len - 1) self.pos += 1;
        return t;
    }

    fn check(self: *Parser, k: tok.Kind) bool {
        return self.cur().kind == k;
    }

    fn match(self: *Parser, k: tok.Kind) bool {
        if (self.check(k)) {
            _ = self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *Parser, k: tok.Kind) !tok.Token {
        if (self.check(k)) return self.advance();
        try self.diags.err("E0100", self.cur().span, "expected {s}, got {s}", .{ tok.kindName(k), tok.kindName(self.cur().kind) });
        return error.ParseError;
    }

    fn slice(self: *Parser, span: source.Span) []const u8 {
        return self.src[span.start..span.end];
    }

    fn intern(self: *Parser, span: source.Span) !ast.StrId {
        return self.arena.intern(self.slice(span));
    }

    fn synchronize(self: *Parser) void {
        while (!self.check(.eof)) {
            switch (self.cur().kind) {
                .semi => {
                    _ = self.advance();
                    return;
                },
                .kw_module, .kw_endmodule, .kw_variant, .kw_struct, .kw_enum, .kw_fn, .kw_pub, .rbrace => return,
                else => _ = self.advance(),
            }
        }
    }

    // ---------- Entry ----------

    pub fn parseUnit(self: *Parser) !ast.Unit {
        var items: std.ArrayList(ast.Item) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        const start = self.cur().span;
        while (!self.check(.eof)) {
            const item = self.parseItem() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try items.append(self.arena.arena.child_allocator, item);
        }
        const end = self.cur().span;
        return .{
            .items = try self.arena.dupeSlice(ast.Item, items.items),
            .span = source.Span.merge(start, end),
        };
    }

    fn parseItem(self: *Parser) !ast.Item {
        const is_pub = self.match(.kw_pub);
        switch (self.cur().kind) {
            .kw_module => {
                const m = try self.parseModule(is_pub);
                return .{ .module = m };
            },
            .kw_generic => {
                // generic <...> module ...
                const m = try self.parseModule(is_pub);
                return .{ .module = m };
            },
            .kw_variant => {
                const v = try self.parseVariantDecl(is_pub);
                return .{ .variant_decl = v };
            },
            .kw_struct => {
                const s = try self.parseStructDecl(is_pub);
                return .{ .struct_decl = s };
            },
            .kw_enum => {
                const e = try self.parseEnumDecl(is_pub);
                return .{ .enum_decl = e };
            },
            .kw_fn => {
                const f = try self.parseFnDecl(is_pub);
                return .{ .fn_decl = f };
            },
            .kw_import => {
                return .{ .import = try self.parseImport() };
            },
            .kw_package => {
                const p = try self.parsePackage(is_pub);
                return .{ .package = p };
            },
            .kw_typedef => {
                _ = self.advance();
                // Accept `typedef <decl>` as a no-op prefix to existing decl forms.
                return self.parseItem();
            },
            .kw_interface => {
                const i = try self.parseInterface(is_pub);
                return .{ .interface = i };
            },
            .kw_virtual => {
                _ = self.advance();
                if (self.check(.kw_class)) {
                    const c = try self.parseClass(is_pub, true);
                    return .{ .class = c };
                }
                if (self.check(.kw_interface)) {
                    const i = try self.parseInterface(is_pub);
                    return .{ .interface = i };
                }
                try self.diags.err("E0150", self.cur().span, "expected 'class' or 'interface' after 'virtual'", .{});
                return error.ParseError;
            },
            .kw_class => {
                const c = try self.parseClass(is_pub, false);
                return .{ .class = c };
            },
            .kw_covergroup => {
                const cg = try self.parseCovergroup(is_pub);
                return .{ .covergroup = cg };
            },
            else => {
                try self.diags.err("E0101", self.cur().span, "expected top-level item, got {s}", .{tok.kindName(self.cur().kind)});
                return error.ParseError;
            },
        }
    }

    fn parseImport(self: *Parser) !ast.Import {
        const start = self.advance().span; // 'import'
        const pkg_tok = try self.expect(.ident);
        var alias: ?ast.StrId = null;
        // Accept `P::Name` and `P::*` forms, or `P as A` shorthand
        if (self.match(.dcolon)) {
            if (self.match(.star)) {
                // import-all: nothing extra
            } else {
                const n = try self.expect(.ident);
                alias = try self.intern(n.span);
            }
        } else if (self.match(.kw_as)) {
            const a = try self.expect(.ident);
            alias = try self.intern(a.span);
        }
        const semi = try self.expect(.semi);
        return .{
            .path = try self.intern(pkg_tok.span),
            .alias = alias,
            .span = source.Span.merge(start, semi.span),
        };
    }

    fn parsePackage(self: *Parser, is_pub: bool) anyerror!*ast.Package {
        const start = self.advance().span; // 'package'
        const n = try self.expect(.ident);
        _ = try self.expect(.semi);
        var items: std.ArrayList(ast.Item) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        while (!self.check(.kw_endpackage) and !self.check(.eof)) {
            const it = self.parseItem() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try items.append(self.arena.arena.child_allocator, it);
        }
        const end = try self.expect(.kw_endpackage);
        const out = try self.arena.create(ast.Package);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .items = try self.arena.dupeSlice(ast.Item, items.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    // ---------- Interface (3.0) ----------

    fn parseInterface(self: *Parser, is_pub: bool) anyerror!*ast.Interface {
        const start = self.advance().span; // 'interface'
        const n = try self.expect(.ident);
        var params: []ast.ParamDecl = &.{};
        if (self.match(.hash)) {
            _ = try self.expect(.lparen);
            params = try self.parseParamDecls();
            _ = try self.expect(.rparen);
        }
        var ports: []ast.Port = &.{};
        if (self.match(.lparen)) {
            ports = try self.parsePortList();
            _ = try self.expect(.rparen);
        }
        _ = try self.expect(.semi);
        var body: std.ArrayList(ast.ModItem) = .empty;
        defer body.deinit(self.arena.arena.child_allocator);
        var modports: std.ArrayList(ast.Modport) = .empty;
        defer modports.deinit(self.arena.arena.child_allocator);
        while (!self.check(.kw_endinterface) and !self.check(.eof)) {
            if (self.check(.kw_modport)) {
                const mp = try self.parseModport();
                try modports.append(self.arena.arena.child_allocator, mp);
                continue;
            }
            const it = self.parseModItem() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try body.append(self.arena.arena.child_allocator, it);
        }
        const end = try self.expect(.kw_endinterface);
        const out = try self.arena.create(ast.Interface);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .params = params,
            .ports = ports,
            .body = try self.arena.dupeSlice(ast.ModItem, body.items),
            .modports = try self.arena.dupeSlice(ast.Modport, modports.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseModport(self: *Parser) !ast.Modport {
        const start = self.advance().span; // 'modport'
        const n = try self.expect(.ident);
        _ = try self.expect(.lparen);
        var items: std.ArrayList(ast.ModportItem) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rparen) and !self.check(.eof)) {
            // groups: input a, b; output c, d; inout e;
            var dir: ast.PortDir = .input;
            switch (self.cur().kind) {
                .kw_input, .kw_in => {
                    _ = self.advance();
                    dir = .input;
                },
                .kw_output, .kw_out => {
                    _ = self.advance();
                    dir = .output;
                },
                .kw_inout => {
                    _ = self.advance();
                    dir = .inout;
                },
                else => {},
            }
            while (true) {
                const id = try self.expect(.ident);
                try items.append(self.arena.arena.child_allocator, .{
                    .dir = dir,
                    .name = try self.intern(id.span),
                    .span = id.span,
                });
                if (!self.match(.comma)) break;
                if (self.check(.kw_input) or self.check(.kw_output) or self.check(.kw_inout) or self.check(.kw_in) or self.check(.kw_out)) break;
            }
        }
        _ = try self.expect(.rparen);
        _ = self.match(.semi);
        return .{
            .name = try self.intern(n.span),
            .items = try self.arena.dupeSlice(ast.ModportItem, items.items),
            .span = start,
        };
    }

    // ---------- Class (3.0) ----------

    fn parseClass(self: *Parser, is_pub: bool, is_virtual: bool) anyerror!*ast.ClassDecl {
        const start = self.advance().span; // 'class'
        const n = try self.expect(.ident);
        var parent: ?ast.StrId = null;
        var parent_args: []*ast.Expr = &.{};
        if (self.match(.kw_extends)) {
            const pn = try self.expect(.ident);
            parent = try self.intern(pn.span);
            if (self.match(.lparen)) {
                var args: std.ArrayList(*ast.Expr) = .empty;
                defer args.deinit(self.arena.arena.child_allocator);
                while (!self.check(.rparen)) {
                    const a = try self.parseExpr();
                    try args.append(self.arena.arena.child_allocator, a);
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.rparen);
                parent_args = try self.arena.dupeSlice(*ast.Expr, args.items);
            }
        }
        _ = try self.expect(.semi);
        var members: std.ArrayList(ast.ClassMember) = .empty;
        defer members.deinit(self.arena.arena.child_allocator);
        while (!self.check(.kw_endclass) and !self.check(.eof)) {
            const m = self.parseClassMember() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try members.append(self.arena.arena.child_allocator, m);
        }
        const end = try self.expect(.kw_endclass);
        const out = try self.arena.create(ast.ClassDecl);
        out.* = .{
            .is_pub = is_pub,
            .is_virtual = is_virtual,
            .name = try self.intern(n.span),
            .parent = parent,
            .parent_args = parent_args,
            .members = try self.arena.dupeSlice(ast.ClassMember, members.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseClassMember(self: *Parser) anyerror!ast.ClassMember {
        var access: ast.Access = .public;
        var is_static = false;
        var is_virtual = false;
        var rand_kind: ast.RandKind = .none;
        // Modifiers (any order, in any combination):
        while (true) {
            switch (self.cur().kind) {
                .kw_local => {
                    _ = self.advance();
                    access = .local;
                },
                .kw_protected => {
                    _ = self.advance();
                    access = .protected;
                },
                .kw_static => {
                    _ = self.advance();
                    is_static = true;
                },
                .kw_virtual => {
                    _ = self.advance();
                    is_virtual = true;
                },
                .kw_rand => {
                    _ = self.advance();
                    rand_kind = .rand;
                },
                .kw_randc => {
                    _ = self.advance();
                    rand_kind = .randc;
                },
                else => break,
            }
        }
        switch (self.cur().kind) {
            .kw_function => {
                _ = self.advance();
                const m = try self.parseClassMethod(false, access, is_virtual, is_static);
                if (m.name == try self.arena.intern("new")) return .{ .constructor = m };
                return .{ .method = m };
            },
            .kw_task => {
                _ = self.advance();
                const m = try self.parseClassMethod(true, access, is_virtual, is_static);
                return .{ .method = m };
            },
            .kw_constraint => {
                const cb = try self.parseConstraintBlock();
                return .{ .constraint = cb };
            },
            .kw_covergroup => {
                const cg = try self.parseCovergroup(false);
                return .{ .covergroup_inst = cg };
            },
            else => {
                // Field: <type> <name> [= init];
                const start = self.cur().span;
                const ty = try self.parseTypeExpr();
                const n = try self.expect(.ident);
                var init_e: ?*ast.Expr = null;
                if (self.match(.assign)) init_e = try self.parseExpr();
                _ = try self.expect(.semi);
                return .{ .field = .{
                    .access = access,
                    .is_static = is_static,
                    .rand_kind = rand_kind,
                    .name = try self.intern(n.span),
                    .ty = ty,
                    .init = init_e,
                    .span = source.Span.merge(start, self.cur().span),
                } };
            },
        }
    }

    fn parseClassMethod(self: *Parser, is_task: bool, access: ast.Access, is_virtual: bool, is_static: bool) anyerror!ast.ClassMethod {
        const start = self.cur().span;
        // Optional return type for functions; tasks have none.
        var ret_ty: ?*ast.TypeExpr = null;
        // The method name comes after an optional return type for fn:
        // function <type>? new(...);  OR  function <type>? name(...);
        // We try to look ahead for ident followed by '(' or ';'.
        if (!is_task and !self.check(.kw_new)) {
            // Try to parse a return type: it's a type if followed by ident...
            // Handle `void` keyword as no-return.
            if (self.match(.kw_void)) {
                ret_ty = null;
            } else if (self.check(.ident) and self.peek(1).kind == .lparen) {
                // bare name without return type
            } else {
                // Heuristic: if cur is a type-start, parse type
                if (isTypeStart(self.cur().kind)) {
                    ret_ty = try self.parseTypeExpr();
                }
            }
        }
        var name: ast.StrId = 0;
        if (self.match(.kw_new)) {
            name = try self.arena.intern("new");
        } else {
            const n = try self.expect(.ident);
            name = try self.intern(n.span);
        }
        var params: []ast.FnParam = &.{};
        if (self.match(.lparen)) {
            var pl: std.ArrayList(ast.FnParam) = .empty;
            defer pl.deinit(self.arena.arena.child_allocator);
            if (!self.check(.rparen)) {
                while (true) {
                    const ps = self.cur().span;
                    // direction prefix optional (input/output/inout)
                    _ = self.match(.kw_input);
                    _ = self.match(.kw_output);
                    _ = self.match(.kw_inout);
                    // type (optional - SV defaults to logic)
                    var pty: *ast.TypeExpr = undefined;
                    if (isTypeStart(self.cur().kind) and !(self.check(.ident) and self.peek(1).kind == .comma) and !(self.check(.ident) and self.peek(1).kind == .rparen) and !(self.check(.ident) and self.peek(1).kind == .assign)) {
                        pty = try self.parseTypeExpr();
                    } else {
                        const t = try self.arena.create(ast.TypeExpr);
                        t.* = .{ .kind = .{ .named = .{ .name = try self.arena.intern("logic") } }, .span = self.cur().span };
                        pty = t;
                    }
                    const pn = try self.expect(.ident);
                    if (self.match(.assign)) _ = try self.parseExpr();
                    try pl.append(self.arena.arena.child_allocator, .{
                        .name = try self.intern(pn.span),
                        .ty = pty,
                        .span = source.Span.merge(ps, pn.span),
                    });
                    if (!self.match(.comma)) break;
                }
            }
            _ = try self.expect(.rparen);
            params = try self.arena.dupeSlice(ast.FnParam, pl.items);
        }
        _ = try self.expect(.semi);
        // Body until endfunction / endtask
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        defer stmts.deinit(self.arena.arena.child_allocator);
        const close: tok.Kind = if (is_task) .kw_endtask else .kw_endfunction;
        while (!self.check(close) and !self.check(.eof)) {
            const s = self.parseStmt() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try stmts.append(self.arena.arena.child_allocator, s);
        }
        const end = try self.expect(close);
        const body = try self.arena.create(ast.Block);
        body.* = .{
            .stmts = try self.arena.dupeSlice(ast.Stmt, stmts.items),
            .span = source.Span.merge(start, end.span),
        };
        return .{
            .access = access,
            .is_virtual = is_virtual,
            .is_static = is_static,
            .is_task = is_task,
            .name = name,
            .params = params,
            .ret_ty = ret_ty,
            .body = body,
            .span = source.Span.merge(start, end.span),
        };
    }

    fn parseConstraintBlock(self: *Parser) anyerror!ast.ConstraintBlock {
        const start = self.advance().span; // 'constraint'
        const n = try self.expect(.ident);
        _ = try self.expect(.lbrace);
        var items: std.ArrayList(ast.ConstraintItem) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const it = try self.parseConstraintItem();
            try items.append(self.arena.arena.child_allocator, it);
        }
        _ = try self.expect(.rbrace);
        return .{
            .name = try self.intern(n.span),
            .items = try self.arena.dupeSlice(ast.ConstraintItem, items.items),
            .span = start,
        };
    }

    fn parseConstraintItem(self: *Parser) anyerror!ast.ConstraintItem {
        if (self.check(.kw_if)) {
            const start = self.advance().span;
            _ = try self.expect(.lparen);
            const cond = try self.parseExpr();
            _ = try self.expect(.rparen);
            _ = try self.expect(.lbrace);
            var inner: std.ArrayList(ast.ConstraintItem) = .empty;
            defer inner.deinit(self.arena.arena.child_allocator);
            while (!self.check(.rbrace) and !self.check(.eof)) {
                const it = try self.parseConstraintItem();
                try inner.append(self.arena.arena.child_allocator, it);
            }
            _ = try self.expect(.rbrace);
            return .{ .if_ = .{
                .cond = cond,
                .body = try self.arena.dupeSlice(ast.ConstraintItem, inner.items),
                .span = start,
            } };
        }
        // expr [inside { ranges }] ;
        const e = try self.parseExpr();
        if (self.match(.kw_inside)) {
            _ = try self.expect(.lbrace);
            var ranges: std.ArrayList(*ast.Expr) = .empty;
            defer ranges.deinit(self.arena.arena.child_allocator);
            while (!self.check(.rbrace)) {
                if (self.match(.lbrack)) {
                    // [lo:hi]
                    const lo = try self.parseExpr();
                    _ = try self.expect(.colon);
                    const hi = try self.parseExpr();
                    _ = try self.expect(.rbrack);
                    const slice_e = try self.arena.create(ast.Expr);
                    slice_e.* = .{ .kind = .{ .slice = .{ .base = lo, .msb = lo, .lsb = hi } }, .span = e.span };
                    try ranges.append(self.arena.arena.child_allocator, slice_e);
                } else {
                    const v = try self.parseExpr();
                    try ranges.append(self.arena.arena.child_allocator, v);
                }
                if (!self.match(.comma)) break;
            }
            _ = try self.expect(.rbrace);
            _ = try self.expect(.semi);
            return .{ .inside = .{
                .target = e,
                .ranges = try self.arena.dupeSlice(*ast.Expr, ranges.items),
                .span = e.span,
            } };
        }
        _ = try self.expect(.semi);
        return .{ .expr = e };
    }

    fn parseCovergroup(self: *Parser, is_pub: bool) anyerror!*ast.CovergroupDecl {
        const start = self.advance().span; // 'covergroup'
        const n = try self.expect(.ident);
        if (self.match(.lparen)) {
            // Skip optional formal args list — accept identifiers separated by commas
            while (!self.check(.rparen) and !self.check(.eof)) _ = self.advance();
            _ = try self.expect(.rparen);
        }
        // Optional `@(...)` sample event
        if (self.match(.at)) {
            if (self.match(.lparen)) {
                while (!self.check(.rparen) and !self.check(.eof)) _ = self.advance();
                _ = try self.expect(.rparen);
            }
        }
        _ = try self.expect(.semi);
        var coverpoints: std.ArrayList(ast.Coverpoint) = .empty;
        defer coverpoints.deinit(self.arena.arena.child_allocator);
        while (!self.check(.kw_endgroup) and !self.check(.eof)) {
            // Coverpoint: <name>: coverpoint <expr> { bins ... }
            // Or just: coverpoint <expr> { bins ... }
            var cp_name: ?ast.StrId = null;
            const cp_start = self.cur().span;
            if (self.check(.ident) and self.peek(1).kind == .colon and self.peek(2).kind == .kw_coverpoint) {
                const idn = self.advance();
                _ = self.advance();
                cp_name = try self.intern(idn.span);
            }
            if (!self.match(.kw_coverpoint)) {
                // unrecognised — advance to skip
                _ = self.advance();
                continue;
            }
            const target = try self.parseExpr();
            var bins: std.ArrayList(ast.BinSpec) = .empty;
            defer bins.deinit(self.arena.arena.child_allocator);
            if (self.match(.lbrace)) {
                while (!self.check(.rbrace) and !self.check(.eof)) {
                    const b_start = self.cur().span;
                    var kind: ast.BinKind = .hit;
                    if (self.match(.kw_illegal_bins)) kind = .illegal
                    else if (self.match(.kw_ignore_bins)) kind = .ignore
                    else if (!self.match(.kw_bins)) {
                        _ = self.advance();
                        continue;
                    }
                    const bn = try self.expect(.ident);
                    if (self.match(.lbrack)) _ = try self.expect(.rbrack);
                    _ = try self.expect(.assign);
                    _ = try self.expect(.lbrace);
                    var ranges: std.ArrayList(ast.BinRange) = .empty;
                    defer ranges.deinit(self.arena.arena.child_allocator);
                    while (!self.check(.rbrace)) {
                        if (self.match(.lbrack)) {
                            const lo_e = try self.parseExpr();
                            _ = try self.expect(.colon);
                            const hi_e = try self.parseExpr();
                            _ = try self.expect(.rbrack);
                            const lo: i64 = constFold(lo_e) orelse 0;
                            const hi: i64 = constFold(hi_e) orelse 0;
                            try ranges.append(self.arena.arena.child_allocator, .{ .range = .{ .lo = lo, .hi = hi } });
                        } else {
                            const v_e = try self.parseExpr();
                            if (constFold(v_e)) |v| {
                                try ranges.append(self.arena.arena.child_allocator, .{ .single = v });
                            } else {
                                try ranges.append(self.arena.arena.child_allocator, .{ .expr = v_e });
                            }
                        }
                        if (!self.match(.comma)) break;
                    }
                    _ = try self.expect(.rbrace);
                    _ = try self.expect(.semi);
                    try bins.append(self.arena.arena.child_allocator, .{
                        .name = try self.intern(bn.span),
                        .kind = kind,
                        .ranges = try self.arena.dupeSlice(ast.BinRange, ranges.items),
                        .span = b_start,
                    });
                }
                _ = try self.expect(.rbrace);
            }
            _ = self.match(.semi);
            try coverpoints.append(self.arena.arena.child_allocator, .{
                .name = cp_name orelse try self.arena.intern("cp"),
                .target = target,
                .bins = try self.arena.dupeSlice(ast.BinSpec, bins.items),
                .span = cp_start,
            });
        }
        const end = try self.expect(.kw_endgroup);
        const out = try self.arena.create(ast.CovergroupDecl);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .coverpoints = try self.arena.dupeSlice(ast.Coverpoint, coverpoints.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    // ---------- Module ----------

    fn parseModule(self: *Parser, is_pub: bool) !*ast.Module {
        const start = self.cur().span;
        var generics: []ast.GenericParam = &.{};
        if (self.match(.kw_generic)) {
            generics = try self.parseGenericParams();
        }
        _ = try self.expect(.kw_module);
        const name_tok = try self.expect(.ident);
        const name = try self.intern(name_tok.span);

        var params: []ast.ParamDecl = &.{};
        if (self.match(.hash)) {
            _ = try self.expect(.lparen);
            params = try self.parseParamDecls();
            _ = try self.expect(.rparen);
        }

        var ports: []ast.Port = &.{};
        if (self.match(.lparen)) {
            ports = try self.parsePortList();
            _ = try self.expect(.rparen);
        }

        // Two body styles:
        //   ; ... endmodule  (SV style)
        //   { ... }          (svpp style)
        var body_items: std.ArrayList(ast.ModItem) = .empty;
        defer body_items.deinit(self.arena.arena.child_allocator);
        var end_span: source.Span = undefined;

        if (self.match(.semi)) {
            while (!self.check(.kw_endmodule) and !self.check(.eof)) {
                const it = self.parseModItem() catch {
                    const before = self.pos;
                    self.synchronize();
                    if (self.pos == before) _ = self.advance();
                    continue;
                };
                try body_items.append(self.arena.arena.child_allocator, it);
            }
            end_span = (try self.expect(.kw_endmodule)).span;
        } else if (self.match(.lbrace)) {
            while (!self.check(.rbrace) and !self.check(.eof)) {
                const it = self.parseModItem() catch {
                    const before = self.pos;
                    self.synchronize();
                    if (self.pos == before) _ = self.advance();
                    continue;
                };
                try body_items.append(self.arena.arena.child_allocator, it);
            }
            end_span = (try self.expect(.rbrace)).span;
        } else {
            try self.diags.err("E0102", self.cur().span, "expected ';' or '{{' to start module body", .{});
            return error.ParseError;
        }

        const m = try self.arena.create(ast.Module);
        m.* = .{
            .is_pub = is_pub,
            .name = name,
            .generics = generics,
            .params = params,
            .ports = ports,
            .body = try self.arena.dupeSlice(ast.ModItem, body_items.items),
            .span = source.Span.merge(start, end_span),
        };
        return m;
    }

    fn parseGenericParams(self: *Parser) ![]ast.GenericParam {
        _ = try self.expect(.lt);
        const saved = self.in_type_args;
        self.in_type_args = true;
        defer self.in_type_args = saved;
        var out: std.ArrayList(ast.GenericParam) = .empty;
        defer out.deinit(self.arena.arena.child_allocator);
        if (!self.check(.gt)) {
            while (true) {
                const start = self.cur().span;
                // Two forms: `Name : Type [= default]` or `Name [= default]` (type param)
                // We also accept SV-style: `int Name = default`
                var ty: ?*ast.TypeExpr = null;
                var name: ast.StrId = 0;
                if (self.check(.kw_int) or self.check(.kw_uint) or self.check(.kw_logic) or self.check(.kw_bit) or self.check(.kw_real) or self.check(.kw_bool)) {
                    ty = try self.parseTypeExpr();
                    const n = try self.expect(.ident);
                    name = try self.intern(n.span);
                } else {
                    const n = try self.expect(.ident);
                    name = try self.intern(n.span);
                    if (self.match(.colon)) {
                        ty = try self.parseTypeExpr();
                    }
                }
                var default: ?*ast.Expr = null;
                if (self.match(.assign)) default = try self.parseExpr();
                try out.append(self.arena.arena.child_allocator, .{
                    .name = name,
                    .ty = ty,
                    .default = default,
                    .span = source.Span.merge(start, self.cur().span),
                });
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.gt);
        return self.arena.dupeSlice(ast.GenericParam, out.items);
    }

    fn parseParamDecls(self: *Parser) ![]ast.ParamDecl {
        var out: std.ArrayList(ast.ParamDecl) = .empty;
        defer out.deinit(self.arena.arena.child_allocator);
        if (self.check(.rparen)) return self.arena.dupeSlice(ast.ParamDecl, out.items);
        while (true) {
            const start = self.cur().span;
            var is_local = false;
            if (self.match(.kw_parameter)) {} else if (self.match(.kw_localparam)) {
                is_local = true;
            }
            // Optional type
            var ty: ?*ast.TypeExpr = null;
            // Heuristic: if next is type-keyword or `[` we read a type
            if (isTypeStart(self.cur().kind)) ty = try self.parseTypeExpr();
            const n = try self.expect(.ident);
            const name = try self.intern(n.span);
            var value: ?*ast.Expr = null;
            if (self.match(.assign)) value = try self.parseExpr();
            try out.append(self.arena.arena.child_allocator, .{
                .is_local = is_local,
                .name = name,
                .ty = ty,
                .value = value,
                .span = source.Span.merge(start, self.cur().span),
            });
            if (!self.match(.comma)) break;
        }
        return self.arena.dupeSlice(ast.ParamDecl, out.items);
    }

    fn parsePortList(self: *Parser) ![]ast.Port {
        var out: std.ArrayList(ast.Port) = .empty;
        defer out.deinit(self.arena.arena.child_allocator);
        if (self.check(.rparen)) return self.arena.dupeSlice(ast.Port, out.items);
        while (true) {
            const start = self.cur().span;
            // Interface port form: `IName.modport PortName` (or `IName PortName`).
            if (self.check(.ident) and (self.peek(1).kind == .dot or (self.peek(1).kind == .ident and self.peek(2).kind != .dot))) {
                const iname = self.advance();
                if (self.match(.dot)) {
                    _ = try self.expect(.ident); // modport name
                }
                const pname = try self.expect(.ident);
                const ty = try self.arena.create(ast.TypeExpr);
                ty.* = .{ .kind = .{ .named = .{ .name = try self.intern(iname.span) } }, .span = iname.span };
                try out.append(self.arena.arena.child_allocator, .{
                    .dir = .inout,
                    .name = try self.intern(pname.span),
                    .ty = ty,
                    .default = null,
                    .span = source.Span.merge(start, pname.span),
                });
                if (!self.match(.comma)) break;
                continue;
            }
            // Direction: input/output/inout OR svpp `in`/`out`
            var dir: ast.PortDir = .input;
            switch (self.cur().kind) {
                .kw_input, .kw_in => {
                    _ = self.advance();
                    dir = .input;
                },
                .kw_output, .kw_out => {
                    _ = self.advance();
                    dir = .output;
                },
                .kw_inout => {
                    _ = self.advance();
                    dir = .inout;
                },
                else => {
                    try self.diags.err("E0103", self.cur().span, "expected port direction", .{});
                    return error.ParseError;
                },
            }
            // svpp form: `name : Type`
            // sv  form: `Type name`
            var ty: *ast.TypeExpr = undefined;
            var name: ast.StrId = 0;
            if (self.check(.ident) and self.peek(1).kind == .colon) {
                const n = self.advance();
                _ = self.advance(); // colon
                name = try self.intern(n.span);
                ty = try self.parseTypeExpr();
            } else {
                ty = try self.parseTypeExpr();
                const n = try self.expect(.ident);
                name = try self.intern(n.span);
            }
            var default: ?*ast.Expr = null;
            if (self.match(.assign)) default = try self.parseExpr();
            try out.append(self.arena.arena.child_allocator, .{
                .dir = dir,
                .name = name,
                .ty = ty,
                .default = default,
                .span = source.Span.merge(start, self.cur().span),
            });
            if (!self.match(.comma)) break;
        }
        return self.arena.dupeSlice(ast.Port, out.items);
    }

    // ---------- Module items ----------

    fn parseModItem(self: *Parser) !ast.ModItem {
        switch (self.cur().kind) {
            .kw_import => return .{ .import = try self.parseImport() },
            .kw_generate => return .{ .generate = try self.parseGenerateBlock() },
            .kw_genvar => {
                _ = self.advance();
                const n = try self.expect(.ident);
                _ = try self.expect(.semi);
                // Treat genvar as a simple int variable.
                return .{ .var_decl = .{
                    .kind = .var_,
                    .name = try self.intern(n.span),
                    .ty = null,
                    .init = null,
                    .span = n.span,
                } };
            },
            .kw_typedef => {
                _ = self.advance();
                return self.parseModItem();
            },
            .kw_assign => {
                const start = self.advance().span;
                const target = try self.parseExpr();
                _ = try self.expect(.assign);
                const value = try self.parseExpr();
                const end = try self.expect(.semi);
                return .{ .assign = .{ .target = target, .value = value, .span = source.Span.merge(start, end.span) } };
            },
            .kw_always, .kw_always_ff, .kw_always_comb, .kw_always_latch => {
                return .{ .always = try self.parseAlwaysBlock() };
            },
            .kw_initial => {
                _ = self.advance();
                const blk = try self.parseBlock();
                return .{ .initial = blk };
            },
            .kw_let, .kw_var, .kw_const, .kw_logic, .kw_wire, .kw_reg, .kw_bit => {
                return .{ .var_decl = try self.parseVarDeclSemi() };
            },
            .kw_fn => {
                const f = try self.parseFnDecl(false);
                return .{ .fn_decl = f };
            },
            .kw_variant => {
                const v = try self.parseVariantDecl(false);
                return .{ .typedef = .{ .variant_decl = v } };
            },
            .kw_struct => {
                const s = try self.parseStructDecl(false);
                return .{ .typedef = .{ .struct_decl = s } };
            },
            .kw_enum => {
                const e = try self.parseEnumDecl(false);
                return .{ .typedef = .{ .enum_decl = e } };
            },
            .ident => {
                // Module instantiation: ModName [#(...)] inst_name [(...)] ;
                if (self.peek(1).kind == .ident or self.peek(1).kind == .hash) {
                    return .{ .instance = try self.parseInstance() };
                }
                // Otherwise treat as expression statement / assignment
                return .{ .var_decl = try self.parseVarDeclSemi() };
            },
            else => {
                try self.diags.err("E0104", self.cur().span, "unexpected token in module body: {s}", .{tok.kindName(self.cur().kind)});
                return error.ParseError;
            },
        }
    }

    fn parseInstance(self: *Parser) !ast.Instance {
        const start = self.cur().span;
        const mod_tok = try self.expect(.ident);
        const generic_args: []*ast.Expr = &.{};
        var param_args: []ast.NamedArg = &.{};
        if (self.match(.hash)) {
            _ = try self.expect(.lparen);
            param_args = try self.parseNamedArgs();
            _ = try self.expect(.rparen);
        }
        const inst_tok = try self.expect(.ident);
        var port_args: []ast.NamedArg = &.{};
        if (self.match(.lparen)) {
            port_args = try self.parseNamedArgs();
            _ = try self.expect(.rparen);
        }
        const end = try self.expect(.semi);
        return .{
            .module_name = try self.intern(mod_tok.span),
            .inst_name = try self.intern(inst_tok.span),
            .generic_args = generic_args,
            .param_args = param_args,
            .port_args = port_args,
            .span = source.Span.merge(start, end.span),
        };
    }

    fn parseNamedArgs(self: *Parser) ![]ast.NamedArg {
        var out: std.ArrayList(ast.NamedArg) = .empty;
        defer out.deinit(self.arena.arena.child_allocator);
        if (self.check(.rparen)) return self.arena.dupeSlice(ast.NamedArg, out.items);
        while (true) {
            const start = self.cur().span;
            var name: ?ast.StrId = null;
            // .name(value) or .name or just value
            if (self.check(.dot) and self.peek(1).kind == .ident) {
                _ = self.advance();
                const nm = self.advance();
                name = try self.intern(nm.span);
                if (self.match(.lparen)) {
                    const v = try self.parseExpr();
                    _ = try self.expect(.rparen);
                    try out.append(self.arena.arena.child_allocator, .{
                        .name = name,
                        .value = v,
                        .span = source.Span.merge(start, v.span),
                    });
                } else {
                    // .name  (shorthand: same as .name(name))
                    const id_e = try self.arena.create(ast.Expr);
                    id_e.* = .{ .kind = .{ .ident = name.? }, .span = nm.span };
                    try out.append(self.arena.arena.child_allocator, .{
                        .name = name,
                        .value = id_e,
                        .span = source.Span.merge(start, nm.span),
                    });
                }
            } else {
                const v = try self.parseExpr();
                try out.append(self.arena.arena.child_allocator, .{ .name = null, .value = v, .span = v.span });
            }
            if (!self.match(.comma)) break;
        }
        return self.arena.dupeSlice(ast.NamedArg, out.items);
    }

    fn parseVarDeclSemi(self: *Parser) !ast.VarDecl {
        const start = self.cur().span;
        var kind: ast.VarKind = .let_;
        switch (self.cur().kind) {
            .kw_let => {
                _ = self.advance();
                kind = .let_;
            },
            .kw_var => {
                _ = self.advance();
                kind = .var_;
            },
            .kw_const => {
                _ = self.advance();
                kind = .const_;
            },
            .kw_logic => {
                _ = self.advance();
                kind = .logic_;
            },
            .kw_wire => {
                _ = self.advance();
                kind = .wire_;
            },
            .kw_reg => {
                _ = self.advance();
                kind = .reg_;
            },
            .kw_bit => {
                _ = self.advance();
                kind = .bit_;
            },
            else => {},
        }
        // Optional explicit type after wire/logic/reg/bit (vector specifier)
        var ty: ?*ast.TypeExpr = null;
        if (kind == .logic_ or kind == .wire_ or kind == .reg_ or kind == .bit_) {
            // Possibly followed by signed/unsigned and [msb:lsb]
            if (self.check(.kw_signed) or self.check(.kw_unsigned)) _ = self.advance();
            if (self.check(.lbrack)) {
                ty = try self.parseVectorTypeUsing(kind);
            } else {
                const named = try self.arena.create(ast.TypeExpr);
                const base_name: []const u8 = switch (kind) {
                    .logic_ => "logic",
                    .wire_ => "wire",
                    .reg_ => "reg",
                    .bit_ => "bit",
                    else => "logic",
                };
                named.* = .{
                    .kind = .{ .named = .{ .name = try self.arena.intern(base_name) } },
                    .span = self.cur().span,
                };
                ty = named;
            }
        }
        const name_tok = try self.expect(.ident);
        const name = try self.intern(name_tok.span);
        // Trailing unpacked dimension(s)
        if (self.check(.lbrack)) {
            if (ty == null) {
                ty = try self.parseTypeExprAfterIdent();
            } else {
                ty = try self.parseDimensions(ty.?);
            }
        }
        if (ty == null) {
            // Try `: Type` form
            if (self.match(.colon)) ty = try self.parseTypeExpr();
        }
        var iv: ?*ast.Expr = null;
        if (self.match(.assign)) iv = try self.parseExpr();
        const end = try self.expect(.semi);
        return .{
            .kind = kind,
            .name = name,
            .ty = ty,
            .init = iv,
            .span = source.Span.merge(start, end.span),
        };
    }

    fn parseVectorTypeUsing(self: *Parser, kind: ast.VarKind) !*ast.TypeExpr {
        _ = try self.expect(.lbrack);
        const msb = try self.parseExpr();
        _ = try self.expect(.colon);
        const lsb = try self.parseExpr();
        const rb = try self.expect(.rbrack);
        const elem = try self.arena.create(ast.TypeExpr);
        const base_name: []const u8 = switch (kind) {
            .logic_ => "logic",
            .wire_ => "wire",
            .reg_ => "reg",
            .bit_ => "bit",
            else => "logic",
        };
        elem.* = .{
            .kind = .{ .named = .{ .name = try self.arena.intern(base_name) } },
            .span = msb.span,
        };
        const out = try self.arena.create(ast.TypeExpr);
        out.* = .{
            .kind = .{ .vector = .{ .elem = elem, .msb = msb, .lsb = lsb } },
            .span = source.Span.merge(elem.span, rb.span),
        };
        return out;
    }

    fn parseTypeExprAfterIdent(self: *Parser) !*ast.TypeExpr {
        // Parse trailing [msb:lsb] dimensions
        const elem = try self.arena.create(ast.TypeExpr);
        elem.* = .{
            .kind = .{ .named = .{ .name = try self.arena.intern("logic") } },
            .span = self.cur().span,
        };
        return self.parseDimensions(elem);
    }

    fn parseDimensions(self: *Parser, base: *ast.TypeExpr) !*ast.TypeExpr {
        var current = base;
        while (self.check(.lbrack)) {
            _ = self.advance();
            const first = try self.parseExpr();
            if (self.match(.colon)) {
                const lsb = try self.parseExpr();
                const rb = try self.expect(.rbrack);
                const out = try self.arena.create(ast.TypeExpr);
                out.* = .{
                    .kind = .{ .vector = .{ .elem = current, .msb = first, .lsb = lsb } },
                    .span = source.Span.merge(current.span, rb.span),
                };
                current = out;
            } else {
                const rb = try self.expect(.rbrack);
                const out = try self.arena.create(ast.TypeExpr);
                out.* = .{
                    .kind = .{ .array = .{ .elem = current, .size = first } },
                    .span = source.Span.merge(current.span, rb.span),
                };
                current = out;
            }
        }
        return current;
    }

    // ---------- Generate ----------

    fn parseGenerateBlock(self: *Parser) anyerror!*ast.GenerateBlock {
        const start = self.advance().span; // 'generate' (optional in some flavours)
        var items: std.ArrayList(ast.GenItem) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        while (!self.check(.kw_endgenerate) and !self.check(.eof)) {
            const it = try self.parseGenItem();
            try items.append(self.arena.arena.child_allocator, it);
        }
        const end = try self.expect(.kw_endgenerate);
        const out = try self.arena.create(ast.GenerateBlock);
        out.* = .{
            .items = try self.arena.dupeSlice(ast.GenItem, items.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseGenItem(self: *Parser) anyerror!ast.GenItem {
        switch (self.cur().kind) {
            .kw_if => {
                const start = self.advance().span;
                _ = try self.expect(.lparen);
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen);
                const then_b = try self.parseGenBraceBlock();
                var else_b: ?*ast.GenerateBlock = null;
                if (self.match(.kw_else)) else_b = try self.parseGenBraceBlock();
                return .{ .if_ = .{ .cond = cond, .then_branch = then_b, .else_branch = else_b, .span = start } };
            },
            .kw_for => {
                const start = self.advance().span;
                _ = try self.expect(.lparen);
                // optional `genvar` keyword
                _ = self.match(.kw_genvar);
                const iv = try self.expect(.ident);
                _ = try self.expect(.assign);
                const init_e = try self.parseExpr();
                _ = try self.expect(.semi);
                const cond = try self.parseExpr();
                _ = try self.expect(.semi);
                const step_lhs = try self.expect(.ident);
                _ = try self.expect(.assign);
                const step_value = try self.parseExpr();
                _ = try self.expect(.rparen);
                var label: ?ast.StrId = null;
                if (self.match(.kw_begin)) {
                    if (self.match(.colon)) {
                        const lbl = try self.expect(.ident);
                        label = try self.intern(lbl.span);
                    }
                    var items: std.ArrayList(ast.GenItem) = .empty;
                    defer items.deinit(self.arena.arena.child_allocator);
                    while (!self.check(.kw_end) and !self.check(.eof)) {
                        const it = try self.parseGenItem();
                        try items.append(self.arena.arena.child_allocator, it);
                    }
                    _ = try self.expect(.kw_end);
                    const body = try self.arena.create(ast.GenerateBlock);
                    body.* = .{
                        .items = try self.arena.dupeSlice(ast.GenItem, items.items),
                        .span = start,
                    };
                    return .{ .for_ = .{
                        .iv_name = try self.intern(iv.span),
                        .init = init_e,
                        .cond = cond,
                        .step_lhs = try self.intern(step_lhs.span),
                        .step_value = step_value,
                        .body = body,
                        .label = label,
                        .span = start,
                    } };
                }
                const body = try self.parseGenBraceBlock();
                return .{ .for_ = .{
                    .iv_name = try self.intern(iv.span),
                    .init = init_e,
                    .cond = cond,
                    .step_lhs = try self.intern(step_lhs.span),
                    .step_value = step_value,
                    .body = body,
                    .label = label,
                    .span = start,
                } };
            },
            else => {
                // Plain module item inside a generate scope
                const it = try self.parseModItem();
                return .{ .mod_item = it };
            },
        }
    }

    fn parseGenBraceBlock(self: *Parser) anyerror!*ast.GenerateBlock {
        const start = self.cur().span;
        const open: tok.Kind = if (self.match(.lbrace)) .rbrace else if (self.match(.kw_begin)) .kw_end else .rbrace;
        if (open == .rbrace and self.toks[self.pos - 1].kind != .lbrace) {
            // single mod-item form
            const it = try self.parseGenItem();
            const out = try self.arena.create(ast.GenerateBlock);
            const items_one = try self.arena.dupeSlice(ast.GenItem, &.{it});
            out.* = .{ .items = items_one, .span = start };
            return out;
        }
        var items: std.ArrayList(ast.GenItem) = .empty;
        defer items.deinit(self.arena.arena.child_allocator);
        while (!self.check(open) and !self.check(.eof)) {
            const it = try self.parseGenItem();
            try items.append(self.arena.arena.child_allocator, it);
        }
        const end = try self.expect(open);
        const out = try self.arena.create(ast.GenerateBlock);
        out.* = .{
            .items = try self.arena.dupeSlice(ast.GenItem, items.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    // ---------- Always block ----------

    fn parseAlwaysBlock(self: *Parser) !ast.AlwaysBlock {
        const start = self.cur().span;
        const kind: ast.AlwaysKind = switch (self.cur().kind) {
            .kw_always => .always,
            .kw_always_ff => .always_ff,
            .kw_always_comb => .always_comb,
            .kw_always_latch => .always_latch,
            else => unreachable,
        };
        _ = self.advance();
        var sens: []ast.SensitivityItem = &.{};
        if (self.match(.at)) {
            // @(posedge clk or negedge rst) OR @ (clk)  OR @* OR @ (*)
            if (self.match(.lparen)) {
                sens = try self.parseSensitivity();
                _ = try self.expect(.rparen);
            } else if (self.match(.star)) {
                sens = &.{};
            }
        } else if (self.match(.lparen)) {
            // svpp shorthand: always_ff (posedge clk) {...}
            sens = try self.parseSensitivity();
            _ = try self.expect(.rparen);
        }
        const body = try self.parseBlock();
        return .{
            .kind = kind,
            .sensitivity = sens,
            .body = body,
            .span = source.Span.merge(start, body.span),
        };
    }

    fn parseSensitivity(self: *Parser) ![]ast.SensitivityItem {
        var out: std.ArrayList(ast.SensitivityItem) = .empty;
        defer out.deinit(self.arena.arena.child_allocator);
        if (self.check(.star)) {
            _ = self.advance();
            return self.arena.dupeSlice(ast.SensitivityItem, out.items);
        }
        while (true) {
            const start = self.cur().span;
            var edge: ast.EdgeKind = .level;
            switch (self.cur().kind) {
                .kw_posedge => {
                    _ = self.advance();
                    edge = .posedge;
                },
                .kw_negedge => {
                    _ = self.advance();
                    edge = .negedge;
                },
                else => {},
            }
            const sig = try self.parseExpr();
            try out.append(self.arena.arena.child_allocator, .{
                .edge = edge,
                .signal = sig,
                .span = source.Span.merge(start, sig.span),
            });
            if (self.match(.comma)) continue;
            // SV `or` keyword would be handled here, but we keep it simple
            if (self.check(.ident)) {
                const t = self.cur();
                const text = self.slice(t.span);
                if (std.mem.eql(u8, text, "or")) {
                    _ = self.advance();
                    continue;
                }
            }
            break;
        }
        return self.arena.dupeSlice(ast.SensitivityItem, out.items);
    }

    // ---------- Block / Statements ----------

    fn parseBlock(self: *Parser) !*ast.Block {
        const start = self.cur().span;
        const expect_close: tok.Kind = blk: {
            if (self.match(.lbrace)) break :blk .rbrace;
            if (self.match(.kw_begin)) break :blk .kw_end;
            // single-statement
            var stmts: std.ArrayList(ast.Stmt) = .empty;
            defer stmts.deinit(self.arena.arena.child_allocator);
            const s = try self.parseStmt();
            try stmts.append(self.arena.arena.child_allocator, s);
            const out = try self.arena.create(ast.Block);
            out.* = .{
                .stmts = try self.arena.dupeSlice(ast.Stmt, stmts.items),
                .span = source.Span.merge(start, self.cur().span),
            };
            return out;
        };
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        defer stmts.deinit(self.arena.arena.child_allocator);
        while (!self.check(expect_close) and !self.check(.eof)) {
            const s = self.parseStmt() catch {
                const before = self.pos;
                self.synchronize();
                if (self.pos == before) _ = self.advance();
                continue;
            };
            try stmts.append(self.arena.arena.child_allocator, s);
        }
        const end = try self.expect(expect_close);
        const out = try self.arena.create(ast.Block);
        out.* = .{
            .stmts = try self.arena.dupeSlice(ast.Stmt, stmts.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseStmt(self: *Parser) anyerror!ast.Stmt {
        switch (self.cur().kind) {
            .kw_let, .kw_var, .kw_const, .kw_logic, .kw_wire, .kw_reg, .kw_bit => {
                return .{ .var_decl = try self.parseVarDeclSemi() };
            },
            .kw_if => return .{ .if_ = try self.parseIfStmt() },
            .kw_case => return .{ .case_ = try self.parseCaseStmt() },
            .kw_match => return .{ .match_ = try self.parseMatchStmt() },
            .kw_for => return .{ .for_ = try self.parseForStmt() },
            .kw_while => return .{ .while_ = try self.parseWhileStmt() },
            .kw_return => {
                const start = self.advance().span;
                var v: ?*ast.Expr = null;
                if (!self.check(.semi)) v = try self.parseExpr();
                const end = try self.expect(.semi);
                return .{ .return_ = .{ .value = v, .span = source.Span.merge(start, end.span) } };
            },
            .kw_break => {
                const s = self.advance().span;
                _ = try self.expect(.semi);
                return .{ .break_ = s };
            },
            .kw_continue => {
                const s = self.advance().span;
                _ = try self.expect(.semi);
                return .{ .continue_ = s };
            },
            .kw_skip => {
                const s = self.advance().span;
                _ = try self.expect(.semi);
                return .{ .skip = s };
            },
            .kw_yield => {
                const start = self.advance().span;
                var v: ?*ast.Expr = null;
                if (!self.check(.semi)) v = try self.parseExpr();
                _ = try self.expect(.semi);
                _ = start;
                return .{ .yield_ = v };
            },
            .kw_await => {
                _ = self.advance();
                const e = try self.parseExpr();
                _ = try self.expect(.semi);
                return .{ .await_ = e };
            },
            .hash => {
                const start = self.advance().span;
                const amount = try self.parsePrimary();
                var body: ?*ast.Stmt = null;
                if (!self.check(.semi)) {
                    const inner = try self.parseStmt();
                    const slot = try self.arena.create(ast.Stmt);
                    slot.* = inner;
                    body = slot;
                } else {
                    _ = self.advance();
                }
                return .{ .delay = .{ .amount = amount, .body = body, .span = source.Span.merge(start, self.cur().span) } };
            },
            .kw_forever => {
                const start = self.advance().span;
                const body = try self.parseBlock();
                return .{ .forever_ = .{ .body = body, .span = source.Span.merge(start, body.span) } };
            },
            .kw_repeat => {
                const start = self.advance().span;
                _ = try self.expect(.lparen);
                const cnt = try self.parseExpr();
                _ = try self.expect(.rparen);
                const body = try self.parseBlock();
                return .{ .repeat_ = .{ .count = cnt, .body = body, .span = source.Span.merge(start, body.span) } };
            },
            .kw_fork => {
                const start = self.advance().span;
                var branches: std.ArrayList(*ast.Block) = .empty;
                defer branches.deinit(self.arena.arena.child_allocator);
                while (!self.check(.kw_join) and !self.check(.kw_join_none) and !self.check(.kw_join_any) and !self.check(.eof)) {
                    // Each branch is a single statement or a begin-block; we wrap as a block.
                    if (self.check(.kw_begin) or self.check(.lbrace)) {
                        const b = try self.parseBlock();
                        try branches.append(self.arena.arena.child_allocator, b);
                    } else {
                        const s = try self.parseStmt();
                        const stmts = try self.arena.allocator().alloc(ast.Stmt, 1);
                        stmts[0] = s;
                        const b = try self.arena.create(ast.Block);
                        b.* = .{ .stmts = stmts, .span = start };
                        try branches.append(self.arena.arena.child_allocator, b);
                    }
                }
                var join_kind: ast.JoinKind = .join;
                if (self.match(.kw_join_none)) join_kind = .join_none
                else if (self.match(.kw_join_any)) join_kind = .join_any
                else _ = try self.expect(.kw_join);
                return .{ .fork_ = .{
                    .branches = try self.arena.dupeSlice(*ast.Block, branches.items),
                    .join = join_kind,
                    .span = start,
                } };
            },
            .kw_wait => {
                _ = self.advance();
                _ = try self.expect(.lparen);
                const e = try self.parseExpr();
                _ = try self.expect(.rparen);
                _ = try self.expect(.semi);
                return .{ .wait_ = e };
            },
            .kw_disable => {
                _ = self.advance();
                const n = try self.expect(.ident);
                _ = try self.expect(.semi);
                return .{ .disable_ = try self.intern(n.span) };
            },
            .kw_assert => {
                const start = self.advance().span;
                _ = try self.expect(.lparen);
                const cond = try self.parseExpr();
                _ = try self.expect(.rparen);
                var msg: ?*ast.Expr = null;
                var sev: ast.AssertSeverity = .@"error";
                if (self.match(.kw_else)) {
                    if (self.check(.dollar)) {
                        const dollar_span = self.advance().span;
                        const fn_tok = try self.expect(.ident);
                        const text = self.slice(fn_tok.span);
                        if (std.mem.eql(u8, text, "fatal")) sev = .fatal
                        else if (std.mem.eql(u8, text, "warning")) sev = .warning
                        else if (std.mem.eql(u8, text, "info")) sev = .info
                        else sev = .@"error";
                        if (self.match(.lparen)) {
                            // Collect args; if multiple, build a synthetic Call so
                            // codegen/sim can treat it like an embedded $display.
                            var args: std.ArrayList(*ast.Expr) = .empty;
                            defer args.deinit(self.arena.arena.child_allocator);
                            if (!self.check(.rparen)) {
                                while (true) {
                                    const a = try self.parseExpr();
                                    try args.append(self.arena.arena.child_allocator, a);
                                    if (!self.match(.comma)) break;
                                }
                            }
                            _ = try self.expect(.rparen);
                            if (args.items.len == 1) {
                                msg = args.items[0];
                            } else if (args.items.len > 1) {
                                const buf = try self.arena.allocator().alloc(u8, text.len + 1);
                                buf[0] = '$';
                                @memcpy(buf[1..], text);
                                const fn_id = try self.arena.intern(buf);
                                const callee = try self.arena.create(ast.Expr);
                                callee.* = .{ .kind = .{ .ident = fn_id }, .span = source.Span.merge(dollar_span, fn_tok.span) };
                                const out = try self.arena.create(ast.Expr);
                                out.* = .{
                                    .kind = .{ .call = .{ .callee = callee, .args = try self.arena.dupeSlice(*ast.Expr, args.items) } },
                                    .span = source.Span.merge(dollar_span, self.cur().span),
                                };
                                msg = out;
                            }
                        }
                    }
                }
                _ = try self.expect(.semi);
                return .{ .assert_ = .{ .cond = cond, .msg = msg, .severity = sev, .span = start } };
            },
            .lbrace, .kw_begin => {
                const blk = try self.parseBlock();
                return .{ .block = blk };
            },
            else => {
                // expression OR assignment
                self.stmt_lhs_mode = true;
                const lhs = try self.parseExpr();
                self.stmt_lhs_mode = false;
                const start = lhs.span;
                if (self.match(.assign)) {
                    const rhs = try self.parseExpr();
                    const end = try self.expect(.semi);
                    return .{ .assign = .{ .target = lhs, .value = rhs, .span = source.Span.merge(start, end.span) } };
                }
                if (self.match(.le)) {
                    const rhs = try self.parseExpr();
                    const end = try self.expect(.semi);
                    return .{ .nb_assign = .{ .target = lhs, .value = rhs, .span = source.Span.merge(start, end.span) } };
                }
                _ = try self.expect(.semi);
                return .{ .expr = lhs };
            },
        }
    }

    fn parseIfStmt(self: *Parser) !ast.IfStmt {
        const start = self.advance().span;
        _ = try self.expect(.lparen);
        const cond = try self.parseExpr();
        _ = try self.expect(.rparen);
        const then_b = try self.parseBlock();
        var else_b: ?*ast.Block = null;
        if (self.match(.kw_else)) {
            if (self.check(.kw_if)) {
                // chain: synthesize a block with a single if-stmt
                const inner = try self.parseIfStmt();
                var stmts = try self.arena.allocator().alloc(ast.Stmt, 1);
                stmts[0] = .{ .if_ = inner };
                const blk = try self.arena.create(ast.Block);
                blk.* = .{ .stmts = stmts, .span = inner.span };
                else_b = blk;
            } else {
                else_b = try self.parseBlock();
            }
        }
        return .{
            .cond = cond,
            .then_branch = then_b,
            .else_branch = else_b,
            .span = source.Span.merge(start, self.cur().span),
        };
    }

    fn parseCaseStmt(self: *Parser) !ast.CaseStmt {
        const start = self.advance().span;
        _ = try self.expect(.lparen);
        const scrut = try self.parseExpr();
        _ = try self.expect(.rparen);
        var arms: std.ArrayList(ast.CaseArm) = .empty;
        defer arms.deinit(self.arena.arena.child_allocator);
        var default: ?*ast.Block = null;
        const open_brace = self.match(.lbrace);
        while (!self.check(.kw_endcase) and !self.check(.rbrace) and !self.check(.eof)) {
            if (self.match(.kw_default)) {
                _ = self.match(.colon);
                default = try self.parseBlock();
                continue;
            }
            const arm_start = self.cur().span;
            var values: std.ArrayList(*ast.Expr) = .empty;
            defer values.deinit(self.arena.arena.child_allocator);
            const v0 = try self.parseExpr();
            try values.append(self.arena.arena.child_allocator, v0);
            while (self.match(.comma)) {
                const v = try self.parseExpr();
                try values.append(self.arena.arena.child_allocator, v);
            }
            _ = try self.expect(.colon);
            const body = try self.parseBlock();
            try arms.append(self.arena.arena.child_allocator, .{
                .values = try self.arena.dupeSlice(*ast.Expr, values.items),
                .body = body,
                .span = source.Span.merge(arm_start, body.span),
            });
        }
        if (open_brace) {
            _ = try self.expect(.rbrace);
        } else {
            _ = try self.expect(.kw_endcase);
        }
        return .{
            .scrutinee = scrut,
            .arms = try self.arena.dupeSlice(ast.CaseArm, arms.items),
            .default = default,
            .span = source.Span.merge(start, self.cur().span),
        };
    }

    fn parseMatchStmt(self: *Parser) !ast.MatchStmt {
        const start = self.advance().span;
        const scrut = try self.parseExpr();
        _ = try self.expect(.lbrace);
        var arms: std.ArrayList(ast.MatchArm) = .empty;
        defer arms.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const a_start = self.cur().span;
            const pat = try self.parsePattern();
            _ = try self.expect(.arrow);
            // body: block, single-stmt, or expression
            var body: ast.MatchBody = undefined;
            if (self.check(.lbrace) or self.check(.kw_begin)) {
                body = .{ .block = try self.parseBlock() };
            } else {
                self.stmt_lhs_mode = true;
                const e = try self.parseExpr();
                self.stmt_lhs_mode = false;
                if (self.match(.assign)) {
                    const rhs = try self.parseExpr();
                    // Encode `lhs = rhs` as `__svpp_assign(lhs, rhs)` — same as for-step.
                    const id_e = try self.arena.create(ast.Expr);
                    id_e.* = .{ .kind = .{ .ident = try self.arena.intern("__svpp_assign") }, .span = e.span };
                    const args = try self.arena.allocator().alloc(*ast.Expr, 2);
                    args[0] = e;
                    args[1] = rhs;
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{ .kind = .{ .call = .{ .callee = id_e, .args = args } }, .span = source.Span.merge(e.span, rhs.span) };
                    body = .{ .expr = out };
                } else if (self.match(.le)) {
                    const rhs = try self.parseExpr();
                    const id_e = try self.arena.create(ast.Expr);
                    id_e.* = .{ .kind = .{ .ident = try self.arena.intern("__svpp_nbassign") }, .span = e.span };
                    const args = try self.arena.allocator().alloc(*ast.Expr, 2);
                    args[0] = e;
                    args[1] = rhs;
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{ .kind = .{ .call = .{ .callee = id_e, .args = args } }, .span = source.Span.merge(e.span, rhs.span) };
                    body = .{ .expr = out };
                } else {
                    body = .{ .expr = e };
                }
            }
            _ = self.match(.comma);
            try arms.append(self.arena.arena.child_allocator, .{
                .pattern = pat,
                .body = body,
                .span = source.Span.merge(a_start, self.cur().span),
            });
        }
        const end = try self.expect(.rbrace);
        return .{
            .scrutinee = scrut,
            .arms = try self.arena.dupeSlice(ast.MatchArm, arms.items),
            .span = source.Span.merge(start, end.span),
        };
    }

    fn parsePattern(self: *Parser) !*ast.Pattern {
        const start = self.cur().span;
        if (self.check(.ident) and self.peek(0).kind == .ident) {
            const text = self.slice(self.cur().span);
            if (std.mem.eql(u8, text, "_")) {
                _ = self.advance();
                const out = try self.arena.create(ast.Pattern);
                out.* = .{ .kind = .wildcard, .span = start };
                return out;
            }
        }
        if (self.check(.int_lit)) {
            const t = self.advance();
            const v = std.fmt.parseInt(i64, self.slice(t.span), 0) catch 0;
            const out = try self.arena.create(ast.Pattern);
            out.* = .{ .kind = .{ .int_lit = v }, .span = t.span };
            return out;
        }
        if (self.check(.ident)) {
            // could be: Name, Path::Name, Name(args), Name{fields}
            var path: std.ArrayList(ast.StrId) = .empty;
            defer path.deinit(self.arena.arena.child_allocator);
            const first = self.advance();
            try path.append(self.arena.arena.child_allocator, try self.intern(first.span));
            while (self.match(.dcolon)) {
                const n = try self.expect(.ident);
                try path.append(self.arena.arena.child_allocator, try self.intern(n.span));
            }
            // if it's a single lowercase identifier with no following ( / {, treat as binding
            if (path.items.len == 1 and !self.check(.lparen) and !self.check(.lbrace)) {
                const out = try self.arena.create(ast.Pattern);
                out.* = .{ .kind = .{ .binding = path.items[0] }, .span = first.span };
                return out;
            }
            var fields: std.ArrayList(ast.FieldPattern) = .empty;
            defer fields.deinit(self.arena.arena.child_allocator);
            var is_named = false;
            if (self.match(.lparen)) {
                while (!self.check(.rparen)) {
                    const fs = self.cur().span;
                    const inner = try self.parsePattern();
                    try fields.append(self.arena.arena.child_allocator, .{
                        .name = null,
                        .pattern = inner,
                        .span = source.Span.merge(fs, inner.span),
                    });
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.rparen);
            } else if (self.match(.lbrace)) {
                is_named = true;
                while (!self.check(.rbrace)) {
                    const fs = self.cur().span;
                    const n = try self.expect(.ident);
                    var p_inner: *ast.Pattern = undefined;
                    if (self.match(.colon)) {
                        p_inner = try self.parsePattern();
                    } else {
                        // shorthand: { name } binds 'name'
                        p_inner = try self.arena.create(ast.Pattern);
                        p_inner.* = .{ .kind = .{ .binding = try self.intern(n.span) }, .span = n.span };
                    }
                    try fields.append(self.arena.arena.child_allocator, .{
                        .name = try self.intern(n.span),
                        .pattern = p_inner,
                        .span = source.Span.merge(fs, p_inner.span),
                    });
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.rbrace);
            }
            const out = try self.arena.create(ast.Pattern);
            out.* = .{
                .kind = .{ .variant = .{
                    .path = try self.arena.dupeSlice(ast.StrId, path.items),
                    .fields = try self.arena.dupeSlice(ast.FieldPattern, fields.items),
                    .is_named = is_named,
                } },
                .span = source.Span.merge(start, self.cur().span),
            };
            return out;
        }
        try self.diags.err("E0110", self.cur().span, "expected pattern", .{});
        return error.ParseError;
    }

    fn parseForStmt(self: *Parser) !ast.ForStmt {
        const start = self.advance().span;
        _ = try self.expect(.lparen);
        var init_decl: ?ast.VarDecl = null;
        var init_expr: ?*ast.Expr = null;
        if (self.check(.kw_let) or self.check(.kw_var) or self.check(.kw_int) or self.check(.kw_logic)) {
            init_decl = try self.parseVarDeclSemi();
        } else if (!self.check(.semi)) {
            init_expr = try self.parseExpr();
            _ = try self.expect(.semi);
        } else {
            _ = self.advance();
        }
        var cond: ?*ast.Expr = null;
        if (!self.check(.semi)) cond = try self.parseExpr();
        _ = try self.expect(.semi);
        var step: ?*ast.Expr = null;
        if (!self.check(.rparen)) {
            // Allow `lhs = rhs` step (assignment-as-expression for SV compatibility)
            const lhs = try self.parseExpr();
            if (self.match(.assign)) {
                const rhs = try self.parseExpr();
                const out = try self.arena.create(ast.Expr);
                // Encode as a call: __svpp_assign(lhs, rhs) — codegen specializes.
                const id_e = try self.arena.create(ast.Expr);
                id_e.* = .{ .kind = .{ .ident = try self.arena.intern("__svpp_assign") }, .span = lhs.span };
                const args = try self.arena.allocator().alloc(*ast.Expr, 2);
                args[0] = lhs;
                args[1] = rhs;
                out.* = .{ .kind = .{ .call = .{ .callee = id_e, .args = args } }, .span = source.Span.merge(lhs.span, rhs.span) };
                step = out;
            } else {
                step = lhs;
            }
        }
        _ = try self.expect(.rparen);
        const body = try self.parseBlock();
        return .{
            .init_decl = init_decl,
            .init_expr = init_expr,
            .cond = cond,
            .step = step,
            .body = body,
            .span = source.Span.merge(start, body.span),
        };
    }

    fn parseWhileStmt(self: *Parser) !ast.WhileStmt {
        const start = self.advance().span;
        _ = try self.expect(.lparen);
        const cond = try self.parseExpr();
        _ = try self.expect(.rparen);
        const body = try self.parseBlock();
        return .{ .cond = cond, .body = body, .span = source.Span.merge(start, body.span) };
    }

    // ---------- Variant / Struct / Enum / Fn ----------

    fn parseVariantDecl(self: *Parser, is_pub: bool) !*ast.VariantDecl {
        const start = self.advance().span; // 'variant'
        const n = try self.expect(.ident);
        _ = try self.expect(.lbrace);
        var cases: std.ArrayList(ast.VariantCase) = .empty;
        defer cases.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const cs = self.cur().span;
            const cn = try self.expect(.ident);
            var fields: std.ArrayList(ast.VariantField) = .empty;
            defer fields.deinit(self.arena.arena.child_allocator);
            var is_named = false;
            if (self.match(.lparen)) {
                while (!self.check(.rparen)) {
                    const fs = self.cur().span;
                    const ty = try self.parseTypeExpr();
                    try fields.append(self.arena.arena.child_allocator, .{
                        .name = null,
                        .ty = ty,
                        .span = source.Span.merge(fs, ty.span),
                    });
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.rparen);
            } else if (self.match(.lbrace)) {
                is_named = true;
                while (!self.check(.rbrace)) {
                    const fs = self.cur().span;
                    const fn_tok = try self.expect(.ident);
                    _ = try self.expect(.colon);
                    const ty = try self.parseTypeExpr();
                    try fields.append(self.arena.arena.child_allocator, .{
                        .name = try self.intern(fn_tok.span),
                        .ty = ty,
                        .span = source.Span.merge(fs, ty.span),
                    });
                    if (!self.match(.comma)) break;
                }
                _ = try self.expect(.rbrace);
            }
            try cases.append(self.arena.arena.child_allocator, .{
                .name = try self.intern(cn.span),
                .fields = try self.arena.dupeSlice(ast.VariantField, fields.items),
                .is_named = is_named,
                .span = source.Span.merge(cs, self.cur().span),
            });
            if (!self.match(.comma)) break;
        }
        const end = try self.expect(.rbrace);
        const out = try self.arena.create(ast.VariantDecl);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .cases = try self.arena.dupeSlice(ast.VariantCase, cases.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseStructDecl(self: *Parser, is_pub: bool) !*ast.StructDecl {
        const start = self.advance().span;
        const is_packed = self.match(.kw_packed);
        const n = try self.expect(.ident);
        _ = try self.expect(.lbrace);
        var fields: std.ArrayList(ast.StructField) = .empty;
        defer fields.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const fs = self.cur().span;
            // Two field forms:
            //   name: type;
            //   type name;
            var name_id: ast.StrId = 0;
            var ty: *ast.TypeExpr = undefined;
            if (self.check(.ident) and self.peek(1).kind == .colon) {
                const nm = self.advance();
                _ = self.advance();
                name_id = try self.intern(nm.span);
                ty = try self.parseTypeExpr();
            } else {
                ty = try self.parseTypeExpr();
                const nm = try self.expect(.ident);
                name_id = try self.intern(nm.span);
            }
            _ = try self.expect(.semi);
            try fields.append(self.arena.arena.child_allocator, .{
                .name = name_id,
                .ty = ty,
                .span = source.Span.merge(fs, self.cur().span),
            });
        }
        const end = try self.expect(.rbrace);
        const out = try self.arena.create(ast.StructDecl);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .is_packed = is_packed,
            .fields = try self.arena.dupeSlice(ast.StructField, fields.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseEnumDecl(self: *Parser, is_pub: bool) !*ast.EnumDecl {
        const start = self.advance().span;
        var base_ty: ?*ast.TypeExpr = null;
        if (isTypeStart(self.cur().kind) and !self.check(.ident)) base_ty = try self.parseTypeExpr();
        // Note: for enum we accept either `enum logic[3:0] { ... }` or `enum Name { ... }`
        var name: ast.StrId = 0;
        if (self.check(.ident)) {
            const n = self.advance();
            name = try self.intern(n.span);
        }
        _ = try self.expect(.lbrace);
        var members: std.ArrayList(ast.EnumMember) = .empty;
        defer members.deinit(self.arena.arena.child_allocator);
        while (!self.check(.rbrace) and !self.check(.eof)) {
            const ms = self.cur().span;
            const mn = try self.expect(.ident);
            var v: ?*ast.Expr = null;
            if (self.match(.assign)) v = try self.parseExpr();
            try members.append(self.arena.arena.child_allocator, .{
                .name = try self.intern(mn.span),
                .value = v,
                .span = source.Span.merge(ms, self.cur().span),
            });
            if (!self.match(.comma)) break;
        }
        const end = try self.expect(.rbrace);
        // Allow trailing typedef-name
        if (name == 0 and self.check(.ident)) {
            const n = self.advance();
            name = try self.intern(n.span);
        }
        _ = self.match(.semi);
        const out = try self.arena.create(ast.EnumDecl);
        out.* = .{
            .is_pub = is_pub,
            .name = name,
            .base_ty = base_ty,
            .members = try self.arena.dupeSlice(ast.EnumMember, members.items),
            .span = source.Span.merge(start, end.span),
        };
        return out;
    }

    fn parseFnDecl(self: *Parser, is_pub: bool) !*ast.FnDecl {
        const start = self.advance().span; // 'fn'
        const n = try self.expect(.ident);
        _ = try self.expect(.lparen);
        var params: std.ArrayList(ast.FnParam) = .empty;
        defer params.deinit(self.arena.arena.child_allocator);
        if (!self.check(.rparen)) {
            while (true) {
                const ps = self.cur().span;
                const pn = try self.expect(.ident);
                _ = try self.expect(.colon);
                const ty = try self.parseTypeExpr();
                try params.append(self.arena.arena.child_allocator, .{
                    .name = try self.intern(pn.span),
                    .ty = ty,
                    .span = source.Span.merge(ps, ty.span),
                });
                if (!self.match(.comma)) break;
            }
        }
        _ = try self.expect(.rparen);
        var ret_ty: ?*ast.TypeExpr = null;
        if (self.match(.arrow)) ret_ty = try self.parseTypeExpr();
        const body = try self.parseBlock();
        const out = try self.arena.create(ast.FnDecl);
        out.* = .{
            .is_pub = is_pub,
            .name = try self.intern(n.span),
            .params = try self.arena.dupeSlice(ast.FnParam, params.items),
            .ret_ty = ret_ty,
            .body = body,
            .span = source.Span.merge(start, body.span),
        };
        return out;
    }

    // ---------- Type expressions ----------

    fn isTypeStart(k: tok.Kind) bool {
        return switch (k) {
            .kw_logic, .kw_bit, .kw_reg, .kw_wire, .kw_byte, .kw_int, .kw_longint, .kw_uint, .kw_real, .kw_bool, .kw_string, .kw_signed, .kw_unsigned, .ident, .kw_optional, .lbrack => true,
            else => false,
        };
    }

    fn parseTypeExpr(self: *Parser) anyerror!*ast.TypeExpr {
        const start = self.cur().span;
        // optional<T> or T?
        if (self.match(.kw_optional)) {
            _ = try self.expect(.lt);
            const inner = try self.parseTypeExpr();
            const end = try self.expect(.gt);
            const out = try self.arena.create(ast.TypeExpr);
            out.* = .{ .kind = .{ .optional = inner }, .span = source.Span.merge(start, end.span) };
            return out;
        }
        // Base named type
        var base: *ast.TypeExpr = undefined;
        const t = self.cur();
        switch (t.kind) {
            .kw_logic, .kw_bit, .kw_reg, .kw_wire, .kw_byte, .kw_int, .kw_longint, .kw_uint, .kw_real, .kw_bool, .kw_string => {
                _ = self.advance();
                const text: []const u8 = switch (t.kind) {
                    .kw_logic => "logic",
                    .kw_bit => "bit",
                    .kw_reg => "reg",
                    .kw_wire => "wire",
                    .kw_byte => "byte",
                    .kw_int => "int",
                    .kw_longint => "longint",
                    .kw_uint => "uint",
                    .kw_real => "real",
                    .kw_bool => "bool",
                    .kw_string => "string",
                    else => unreachable,
                };
                base = try self.arena.create(ast.TypeExpr);
                base.* = .{
                    .kind = .{ .named = .{ .name = try self.arena.intern(text) } },
                    .span = t.span,
                };
                if (self.check(.kw_signed) or self.check(.kw_unsigned)) {
                    _ = self.advance();
                }
            },
            .kw_signed, .kw_unsigned => {
                const signed_tok = self.advance();
                base = try self.arena.create(ast.TypeExpr);
                base.* = .{
                    .kind = .{ .named = .{ .name = try self.arena.intern("logic"), .signed = signed_tok.kind == .kw_signed } },
                    .span = signed_tok.span,
                };
            },
            .ident => {
                _ = self.advance();
                const name = try self.intern(t.span);
                if (self.match(.lt)) {
                    var args: std.ArrayList(*ast.TypeExpr) = .empty;
                    defer args.deinit(self.arena.arena.child_allocator);
                    if (!self.check(.gt)) {
                        while (true) {
                            const a = try self.parseTypeExpr();
                            try args.append(self.arena.arena.child_allocator, a);
                            if (!self.match(.comma)) break;
                        }
                    }
                    const end = try self.expect(.gt);
                    base = try self.arena.create(ast.TypeExpr);
                    base.* = .{
                        .kind = .{ .generic_inst = .{ .name = name, .args = try self.arena.dupeSlice(*ast.TypeExpr, args.items) } },
                        .span = source.Span.merge(t.span, end.span),
                    };
                } else {
                    base = try self.arena.create(ast.TypeExpr);
                    base.* = .{ .kind = .{ .named = .{ .name = name } }, .span = t.span };
                }
            },
            .lbrack => {
                // [msb:lsb] preceding type for inline vector
                base = try self.arena.create(ast.TypeExpr);
                base.* = .{
                    .kind = .{ .named = .{ .name = try self.arena.intern("logic") } },
                    .span = t.span,
                };
            },
            else => {
                try self.diags.err("E0120", t.span, "expected type, got {s}", .{tok.kindName(t.kind)});
                return error.ParseError;
            },
        }
        // [msb:lsb] dimensions
        const with_dims = try self.parseDimensions(base);
        // Optional `?` -> optional
        if (self.match(.qmark)) {
            const out = try self.arena.create(ast.TypeExpr);
            out.* = .{ .kind = .{ .optional = with_dims }, .span = source.Span.merge(start, self.cur().span) };
            return out;
        }
        return with_dims;
    }

    // ---------- Expression precedence (Pratt-like) ----------

    pub fn parseExpr(self: *Parser) anyerror!*ast.Expr {
        return self.parseAssignExpr();
    }

    fn parseAssignExpr(self: *Parser) anyerror!*ast.Expr {
        // Conditional has higher priority than `=` only at statement level.
        return self.parseConditional();
    }

    fn parseConditional(self: *Parser) !*ast.Expr {
        const start = self.cur().span;
        const cond = try self.parseImpl();
        if (self.match(.qmark)) {
            const then_e = try self.parseExpr();
            _ = try self.expect(.colon);
            const else_e = try self.parseConditional();
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .cond = .{ .cond = cond, .then_e = then_e, .else_e = else_e } },
                .span = source.Span.merge(start, else_e.span),
            };
            return out;
        }
        if (self.match(.qcolon)) {
            const rhs = try self.parseConditional();
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .coalesce = .{ .lhs = cond, .rhs = rhs } },
                .span = source.Span.merge(start, rhs.span),
            };
            return out;
        }
        return cond;
    }

    fn parseImpl(self: *Parser) !*ast.Expr {
        var lhs = try self.parsePipe();
        while (self.match(.fatarrow_impl)) {
            const rhs = try self.parsePipe();
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .binary = .{ .op = .impl, .lhs = lhs, .rhs = rhs } },
                .span = source.Span.merge(lhs.span, rhs.span),
            };
            lhs = out;
        }
        return lhs;
    }

    fn parsePipe(self: *Parser) !*ast.Expr {
        var lhs = try self.parseLor();
        while (self.match(.pipe_fwd)) {
            const callee = try self.parsePostfix();
            // If callee is a call, prepend lhs to its args; else build a call with one arg.
            const out = try self.arena.create(ast.Expr);
            switch (callee.kind) {
                .call => |c| {
                    var args = try self.arena.allocator().alloc(*ast.Expr, c.args.len + 1);
                    args[0] = lhs;
                    @memcpy(args[1..], c.args);
                    out.* = .{
                        .kind = .{ .call = .{ .callee = c.callee, .args = args } },
                        .span = source.Span.merge(lhs.span, callee.span),
                    };
                },
                else => {
                    var args = try self.arena.allocator().alloc(*ast.Expr, 1);
                    args[0] = lhs;
                    out.* = .{
                        .kind = .{ .call = .{ .callee = callee, .args = args } },
                        .span = source.Span.merge(lhs.span, callee.span),
                    };
                },
            }
            lhs = out;
        }
        return lhs;
    }

    fn binaryFold(self: *Parser, lhs0: *ast.Expr, comptime ops: []const struct { tok.Kind, ast.BinOp }, comptime next: anytype) !*ast.Expr {
        var lhs = lhs0;
        while (true) {
            var matched: ?ast.BinOp = null;
            inline for (ops) |entry| {
                if (matched == null and self.check(entry[0])) {
                    _ = self.advance();
                    matched = entry[1];
                }
            }
            if (matched == null) break;
            const rhs = try next(self);
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .binary = .{ .op = matched.?, .lhs = lhs, .rhs = rhs } },
                .span = source.Span.merge(lhs.span, rhs.span),
            };
            lhs = out;
        }
        return lhs;
    }

    fn parseLor(self: *Parser) !*ast.Expr {
        const lhs = try self.parseLand();
        return self.binaryFold(lhs, &.{.{ .pipepipe, .lor }}, parseLand);
    }

    fn parseLand(self: *Parser) !*ast.Expr {
        const lhs = try self.parseBor();
        return self.binaryFold(lhs, &.{.{ .ampamp, .land }}, parseBor);
    }

    fn parseBor(self: *Parser) !*ast.Expr {
        const lhs = try self.parseBxor();
        return self.binaryFold(lhs, &.{.{ .pipe, .bor }}, parseBxor);
    }

    fn parseBxor(self: *Parser) !*ast.Expr {
        const lhs = try self.parseBand();
        return self.binaryFold(lhs, &.{.{ .caret, .bxor }}, parseBand);
    }

    fn parseBand(self: *Parser) !*ast.Expr {
        const lhs = try self.parseEq();
        return self.binaryFold(lhs, &.{.{ .amp, .band }}, parseEq);
    }

    fn parseEq(self: *Parser) !*ast.Expr {
        const lhs = try self.parseRel();
        return self.binaryFold(lhs, &.{ .{ .eq, .eq }, .{ .neq, .neq } }, parseRel);
    }

    fn parseRel(self: *Parser) !*ast.Expr {
        var lhs = try self.parseShift();
        while (true) {
            var matched: ?ast.BinOp = null;
            if (self.check(.lt)) {
                _ = self.advance();
                matched = .lt;
            } else if (self.check(.gt) and !self.in_type_args) {
                _ = self.advance();
                matched = .gt;
            } else if (self.check(.le) and !self.stmt_lhs_mode) {
                _ = self.advance();
                matched = .le;
            } else if (self.check(.ge) and !self.in_type_args) {
                _ = self.advance();
                matched = .ge;
            }
            if (matched == null) break;
            const rhs = try self.parseShift();
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .binary = .{ .op = matched.?, .lhs = lhs, .rhs = rhs } },
                .span = source.Span.merge(lhs.span, rhs.span),
            };
            lhs = out;
        }
        return lhs;
    }

    fn parseShift(self: *Parser) !*ast.Expr {
        var lhs = try self.parseAdd();
        while (true) {
            var matched: ?ast.BinOp = null;
            if (self.check(.shl)) {
                _ = self.advance();
                matched = .shl;
            } else if (self.check(.shr) and !self.in_type_args) {
                _ = self.advance();
                matched = .shr;
            } else if (self.check(.ashl)) {
                _ = self.advance();
                matched = .ashl;
            } else if (self.check(.ashr) and !self.in_type_args) {
                _ = self.advance();
                matched = .ashr;
            }
            if (matched == null) break;
            const rhs = try self.parseAdd();
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .binary = .{ .op = matched.?, .lhs = lhs, .rhs = rhs } },
                .span = source.Span.merge(lhs.span, rhs.span),
            };
            lhs = out;
        }
        return lhs;
    }

    fn parseAdd(self: *Parser) !*ast.Expr {
        const lhs = try self.parseMul();
        return self.binaryFold(lhs, &.{ .{ .plus, .add }, .{ .minus, .sub } }, parseMul);
    }

    fn parseMul(self: *Parser) !*ast.Expr {
        const lhs = try self.parsePow();
        return self.binaryFold(lhs, &.{ .{ .star, .mul }, .{ .slash, .div }, .{ .percent, .mod } }, parsePow);
    }

    fn parsePow(self: *Parser) !*ast.Expr {
        const lhs = try self.parseUnary();
        if (self.match(.starstar)) {
            const rhs = try self.parsePow(); // right-assoc
            const out = try self.arena.create(ast.Expr);
            out.* = .{
                .kind = .{ .binary = .{ .op = .pow, .lhs = lhs, .rhs = rhs } },
                .span = source.Span.merge(lhs.span, rhs.span),
            };
            return out;
        }
        return lhs;
    }

    fn parseUnary(self: *Parser) anyerror!*ast.Expr {
        const start = self.cur().span;
        switch (self.cur().kind) {
            .plus => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .plus, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .minus => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .minus, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .bang => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .lnot, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .tilde => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .bnot, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .amp => {
                // reduction AND is &x
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .redand, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .pipe => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .redor, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            .caret => {
                _ = self.advance();
                const inner = try self.parseUnary();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unary = .{ .op = .redxor, .operand = inner } }, .span = source.Span.merge(start, inner.span) };
                return out;
            },
            else => return self.parsePostfix(),
        }
    }

    fn parsePostfix(self: *Parser) anyerror!*ast.Expr {
        var e = try self.parsePrimary();
        while (true) {
            switch (self.cur().kind) {
                .lparen => {
                    _ = self.advance();
                    var args: std.ArrayList(*ast.Expr) = .empty;
                    defer args.deinit(self.arena.arena.child_allocator);
                    if (!self.check(.rparen)) {
                        while (true) {
                            const a = try self.parseExpr();
                            try args.append(self.arena.arena.child_allocator, a);
                            if (!self.match(.comma)) break;
                        }
                    }
                    const rp = try self.expect(.rparen);
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .call = .{ .callee = e, .args = try self.arena.dupeSlice(*ast.Expr, args.items) } },
                        .span = source.Span.merge(e.span, rp.span),
                    };
                    e = out;
                },
                .lbrack => {
                    _ = self.advance();
                    const first = try self.parseExpr();
                    if (self.match(.colon)) {
                        const lsb = try self.parseExpr();
                        const rb = try self.expect(.rbrack);
                        const out = try self.arena.create(ast.Expr);
                        out.* = .{
                            .kind = .{ .slice = .{ .base = e, .msb = first, .lsb = lsb } },
                            .span = source.Span.merge(e.span, rb.span),
                        };
                        e = out;
                    } else {
                        const rb = try self.expect(.rbrack);
                        const out = try self.arena.create(ast.Expr);
                        out.* = .{
                            .kind = .{ .index = .{ .base = e, .idx = first } },
                            .span = source.Span.merge(e.span, rb.span),
                        };
                        e = out;
                    }
                },
                .dot => {
                    _ = self.advance();
                    // Accept ident OR `new`/`this`/`super` as field names (SV semantics).
                    var n_span: source.Span = undefined;
                    var n_text: []const u8 = "";
                    if (self.check(.kw_new)) { n_span = self.advance().span; n_text = "new"; }
                    else if (self.check(.kw_this)) { n_span = self.advance().span; n_text = "this"; }
                    else if (self.check(.kw_super)) { n_span = self.advance().span; n_text = "super"; }
                    else {
                        const n = try self.expect(.ident);
                        n_span = n.span;
                        n_text = self.slice(n.span);
                    }
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .field = .{ .base = e, .name = try self.arena.intern(n_text) } },
                        .span = source.Span.merge(e.span, n_span),
                    };
                    e = out;
                },
                .qdot => {
                    _ = self.advance();
                    const n = try self.expect(.ident);
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .qfield = .{ .base = e, .name = try self.intern(n.span) } },
                        .span = source.Span.merge(e.span, n.span),
                    };
                    e = out;
                },
                .dcolon => {
                    // Path: turn ident :: ident :: ... into path
                    var path: std.ArrayList(ast.StrId) = .empty;
                    defer path.deinit(self.arena.arena.child_allocator);
                    switch (e.kind) {
                        .ident => |id| try path.append(self.arena.arena.child_allocator, id),
                        .path => |p| try path.appendSlice(self.arena.arena.child_allocator, p),
                        else => {
                            try self.diags.err("E0130", e.span, "left of '::' must be an identifier or path", .{});
                            return error.ParseError;
                        },
                    }
                    while (self.match(.dcolon)) {
                        const n = try self.expect(.ident);
                        try path.append(self.arena.arena.child_allocator, try self.intern(n.span));
                    }
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .path = try self.arena.dupeSlice(ast.StrId, path.items) },
                        .span = source.Span.merge(e.span, self.cur().span),
                    };
                    e = out;
                },
                else => break,
            }
        }
        return e;
    }

    fn parsePrimary(self: *Parser) anyerror!*ast.Expr {
        const t = self.cur();
        switch (t.kind) {
            .int_lit => {
                _ = self.advance();
                const text = self.slice(t.span);
                const v = parseIntStripUnder(text);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .int_lit = .{ .value = v, .raw = text } }, .span = t.span };
                return out;
            },
            .sized_lit => {
                _ = self.advance();
                const text = self.slice(t.span);
                const sz = parseSizedLit(text);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .sized_lit = sz }, .span = t.span };
                return out;
            },
            .real_lit => {
                _ = self.advance();
                const text = self.slice(t.span);
                const v = std.fmt.parseFloat(f64, text) catch 0.0;
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .real_lit = v }, .span = t.span };
                return out;
            },
            .string_lit => {
                _ = self.advance();
                const text = self.slice(t.span);
                const inner = if (text.len >= 2) text[1 .. text.len - 1] else "";
                const id = try self.arena.intern(inner);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .string_lit = id }, .span = t.span };
                return out;
            },
            .char_lit => {
                _ = self.advance();
                const text = self.slice(t.span);
                const c: u8 = if (text.len >= 3) text[1] else 0;
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .char_lit = c }, .span = t.span };
                return out;
            },
            .unsized_fill => {
                _ = self.advance();
                const text = self.slice(t.span);
                const k: ast.UnsizedFill = if (text.len >= 2) switch (text[1]) {
                    '0' => .zero,
                    '1' => .one,
                    'x', 'X' => .x,
                    'z', 'Z' => .z,
                    else => .zero,
                } else .zero;
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .unsized_fill = k }, .span = t.span };
                return out;
            },
            .kw_true => {
                _ = self.advance();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .bool_lit = true }, .span = t.span };
                return out;
            },
            .kw_false => {
                _ = self.advance();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .bool_lit = false }, .span = t.span };
                return out;
            },
            .kw_none => {
                _ = self.advance();
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .none, .span = t.span };
                return out;
            },
            .kw_some => {
                _ = self.advance();
                _ = try self.expect(.lparen);
                const inner = try self.parseExpr();
                const end = try self.expect(.rparen);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .some = inner }, .span = source.Span.merge(t.span, end.span) };
                return out;
            },
            .kw_match => {
                _ = self.advance();
                const scrut = try self.parseExpr();
                _ = try self.expect(.lbrace);
                var arms: std.ArrayList(ast.MatchArm) = .empty;
                defer arms.deinit(self.arena.arena.child_allocator);
                while (!self.check(.rbrace) and !self.check(.eof)) {
                    const a_start = self.cur().span;
                    const pat = try self.parsePattern();
                    _ = try self.expect(.arrow);
                    var body: ast.MatchBody = undefined;
                    if (self.check(.lbrace) or self.check(.kw_begin)) {
                        body = .{ .block = try self.parseBlock() };
                    } else {
                        const e = try self.parseExpr();
                        body = .{ .expr = e };
                    }
                    _ = self.match(.comma);
                    try arms.append(self.arena.arena.child_allocator, .{
                        .pattern = pat,
                        .body = body,
                        .span = source.Span.merge(a_start, self.cur().span),
                    });
                }
                const end = try self.expect(.rbrace);
                const out = try self.arena.create(ast.Expr);
                out.* = .{
                    .kind = .{ .match = .{ .scrutinee = scrut, .arms = try self.arena.dupeSlice(ast.MatchArm, arms.items) } },
                    .span = source.Span.merge(t.span, end.span),
                };
                return out;
            },
            .lparen => {
                _ = self.advance();
                const e = try self.parseExpr();
                _ = try self.expect(.rparen);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .paren = e }, .span = e.span };
                return out;
            },
            .lbrace => {
                // concat {a,b,c} or replication {N{x}} or struct lit {.x = 1, .y = 2}
                _ = self.advance();
                if (self.check(.dot)) {
                    var fields: std.ArrayList(ast.StructLitField) = .empty;
                    defer fields.deinit(self.arena.arena.child_allocator);
                    while (self.match(.dot)) {
                        const fs = self.cur().span;
                        const n = try self.expect(.ident);
                        _ = try self.expect(.assign);
                        const v = try self.parseExpr();
                        try fields.append(self.arena.arena.child_allocator, .{
                            .name = try self.intern(n.span),
                            .value = v,
                            .span = source.Span.merge(fs, v.span),
                        });
                        if (!self.match(.comma)) break;
                    }
                    const end = try self.expect(.rbrace);
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .struct_lit = .{ .name = null, .fields = try self.arena.dupeSlice(ast.StructLitField, fields.items) } },
                        .span = source.Span.merge(t.span, end.span),
                    };
                    return out;
                }
                const first = try self.parseExpr();
                if (self.match(.lbrace)) {
                    // {N{x}}
                    const inner = try self.parseExpr();
                    _ = try self.expect(.rbrace);
                    const end = try self.expect(.rbrace);
                    const out = try self.arena.create(ast.Expr);
                    out.* = .{
                        .kind = .{ .repl = .{ .count = first, .value = inner } },
                        .span = source.Span.merge(t.span, end.span),
                    };
                    return out;
                }
                var elems: std.ArrayList(*ast.Expr) = .empty;
                defer elems.deinit(self.arena.arena.child_allocator);
                try elems.append(self.arena.arena.child_allocator, first);
                while (self.match(.comma)) {
                    const e = try self.parseExpr();
                    try elems.append(self.arena.arena.child_allocator, e);
                }
                const end = try self.expect(.rbrace);
                const out = try self.arena.create(ast.Expr);
                out.* = .{
                    .kind = .{ .concat = try self.arena.dupeSlice(*ast.Expr, elems.items) },
                    .span = source.Span.merge(t.span, end.span),
                };
                return out;
            },
            .dollar => {
                // System tasks like $display, $monitor — treat as ident
                _ = self.advance();
                const n = try self.expect(.ident);
                const text = self.slice(n.span);
                const buf = try self.arena.allocator().alloc(u8, text.len + 1);
                buf[0] = '$';
                @memcpy(buf[1..], text);
                const id = try self.arena.intern(buf);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .ident = id }, .span = source.Span.merge(t.span, n.span) };
                return out;
            },
            .ident => {
                _ = self.advance();
                const id = try self.intern(t.span);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .ident = id }, .span = t.span };
                return out;
            },
            .kw_super, .kw_this, .kw_null, .kw_new => {
                _ = self.advance();
                const text: []const u8 = switch (t.kind) {
                    .kw_super => "super",
                    .kw_this => "this",
                    .kw_null => "null",
                    .kw_new => "new",
                    else => "",
                };
                const id = try self.arena.intern(text);
                const out = try self.arena.create(ast.Expr);
                out.* = .{ .kind = .{ .ident = id }, .span = t.span };
                return out;
            },
            else => {
                try self.diags.err("E0140", t.span, "expected expression, got {s}", .{tok.kindName(t.kind)});
                return error.ParseError;
            },
        }
    }
};

fn constFold(e: *ast.Expr) ?i64 {
    return switch (e.kind) {
        .int_lit => |il| @intCast(il.value),
        .sized_lit => |sl| @intCast(sl.value),
        .paren => |p| constFold(p),
        .unary => |u| switch (u.op) {
            .minus => if (constFold(u.operand)) |v| -v else null,
            .plus => constFold(u.operand),
            else => null,
        },
        else => null,
    };
}

pub fn parseIntStripUnder(text: []const u8) i128 {
    var v: i128 = 0;
    for (text) |c| {
        if (c == '_') continue;
        if (c >= '0' and c <= '9') v = v * 10 + (c - '0');
    }
    return v;
}

pub fn parseSizedLit(text: []const u8) ast.SizedLit {
    // Format: <size>'<base><digits>
    var i: usize = 0;
    var width: u32 = 0;
    while (i < text.len and text[i] != '\'') : (i += 1) {
        if (text[i] != '_') {
            if (text[i] >= '0' and text[i] <= '9') {
                width = width * 10 + (text[i] - '0');
            }
        }
    }
    if (i >= text.len) return .{ .width = 0, .value = 0, .has_xz = false, .raw = text };
    i += 1; // skip '
    if (i >= text.len) return .{ .width = width, .value = 0, .has_xz = false, .raw = text };
    const base_c = text[i];
    i += 1;
    var value: u128 = 0;
    var has_xz = false;
    const base: u8 = switch (base_c) {
        'b', 'B' => 2,
        'o', 'O' => 8,
        'd', 'D' => 10,
        'h', 'H' => 16,
        else => 16,
    };
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '_') continue;
        if (c == 'x' or c == 'X' or c == 'z' or c == 'Z' or c == '?') {
            has_xz = true;
            value = value * base; // x/z treated as 0 for value
            continue;
        }
        const d: u8 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else if (c >= 'A' and c <= 'F') c - 'A' + 10 else continue;
        value = value * base + d;
    }
    return .{ .width = width, .value = value, .has_xz = has_xz, .raw = text };
}

pub fn parse(
    arena: *ast.Arena,
    file: source.FileId,
    src: []const u8,
    toks: []const tok.Token,
    diags: *diag.Engine,
) !ast.Unit {
    var p = Parser.init(arena, file, src, toks, diags);
    return p.parseUnit();
}
