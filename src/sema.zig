//! Semantic analyzer: name resolution + type checking + elaboration.
const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");
const diag = @import("diag.zig");
const source = @import("source.zig");

pub const Symbol = struct {
    name: ast.StrId,
    kind: SymbolKind,
    span: source.Span,
};

pub const SymbolKind = union(enum) {
    variable: VarSymbol,
    port: PortSymbol,
    parameter: ParamSymbol,
    module: *ast.Module,
    @"struct": *types.StructInfo,
    @"enum": *types.EnumInfo,
    variant: *types.VariantInfo,
    enum_member: EnumMemberSymbol,
    fn_: *ast.FnDecl,
    type_alias: *types.Type,
};

pub const VarSymbol = struct { ty: *types.Type, mutable: bool };
pub const PortSymbol = struct { ty: *types.Type, dir: ast.PortDir };
pub const ParamSymbol = struct { ty: *types.Type, value: ?i64 };
pub const EnumMemberSymbol = struct { @"enum": *types.EnumInfo, value: i64 };

pub const Scope = struct {
    parent: ?*Scope,
    symbols: std.AutoHashMapUnmanaged(ast.StrId, Symbol) = .{},

    pub fn lookup(self: *Scope, name: ast.StrId) ?Symbol {
        var cur: ?*Scope = self;
        while (cur) |s| {
            if (s.symbols.get(name)) |sym| return sym;
            cur = s.parent;
        }
        return null;
    }
};

pub const Sema = struct {
    gpa: std.mem.Allocator,
    arena: *ast.Arena,
    diags: *diag.Engine,
    global: Scope,
    modules: std.AutoHashMapUnmanaged(ast.StrId, *ast.Module) = .{},
    structs: std.AutoHashMapUnmanaged(ast.StrId, *types.StructInfo) = .{},
    enums: std.AutoHashMapUnmanaged(ast.StrId, *types.EnumInfo) = .{},
    variants: std.AutoHashMapUnmanaged(ast.StrId, *types.VariantInfo) = .{},
    fns: std.AutoHashMapUnmanaged(ast.StrId, *ast.FnDecl) = .{},
    interfaces: std.AutoHashMapUnmanaged(ast.StrId, *ast.Interface) = .{},
    classes: std.AutoHashMapUnmanaged(ast.StrId, *ast.ClassDecl) = .{},
    covergroups: std.AutoHashMapUnmanaged(ast.StrId, *ast.CovergroupDecl) = .{},

    pub fn init(gpa: std.mem.Allocator, arena: *ast.Arena, diags: *diag.Engine) Sema {
        return .{
            .gpa = gpa,
            .arena = arena,
            .diags = diags,
            .global = .{ .parent = null },
        };
    }

    pub fn deinit(self: *Sema) void {
        self.global.symbols.deinit(self.gpa);
        self.modules.deinit(self.gpa);
        self.structs.deinit(self.gpa);
        self.enums.deinit(self.gpa);
        self.variants.deinit(self.gpa);
        self.fns.deinit(self.gpa);
        self.interfaces.deinit(self.gpa);
        self.classes.deinit(self.gpa);
        self.covergroups.deinit(self.gpa);
    }

    fn mkType(self: *Sema, kind: types.Type.Kind) !*types.Type {
        const t = try self.arena.create(types.Type);
        t.* = .{ .kind = kind };
        return t;
    }

    pub fn run(self: *Sema, unit: *const ast.Unit) !void {
        // Pass 1: collect top-level decls
        for (unit.items) |it| {
            switch (it) {
                .module => |m| {
                    try self.modules.put(self.gpa, m.name, m);
                    try self.global.symbols.put(self.gpa, m.name, .{
                        .name = m.name,
                        .kind = .{ .module = m },
                        .span = m.span,
                    });
                },
                .variant_decl => |v| try self.collectVariant(v),
                .struct_decl => |s| try self.collectStruct(s),
                .enum_decl => |e| try self.collectEnum(e),
                .fn_decl => |f| {
                    try self.fns.put(self.gpa, f.name, f);
                    try self.global.symbols.put(self.gpa, f.name, .{ .name = f.name, .kind = .{ .fn_ = f }, .span = f.span });
                },
                .import => {},
                .package => |p| try self.collectPackage(p),
                .interface => |i| try self.collectInterface(i),
                .class => |c| try self.collectClass(c),
                .covergroup => |cg| try self.collectCovergroup(cg),
            }
        }
        // Pass 2: check modules
        for (unit.items) |it| {
            switch (it) {
                .module => |m| try self.checkModule(m),
                .fn_decl => |f| try self.checkFn(f, &self.global),
                .package => |p| try self.checkPackage(p),
                .interface => |i| try self.checkInterface(i),
                .class => |c| try self.checkClass(c),
                else => {},
            }
        }
    }

    fn collectInterface(self: *Sema, i: *ast.Interface) !void {
        try self.interfaces.put(self.gpa, i.name, i);
        try self.global.symbols.put(self.gpa, i.name, .{
            .name = i.name,
            .kind = .{ .module = @ptrCast(i) }, // store loosely; codegen handles separately
            .span = i.span,
        });
    }

    fn checkInterface(self: *Sema, i: *ast.Interface) !void {
        var scope: Scope = .{ .parent = &self.global };
        defer scope.symbols.deinit(self.gpa);
        for (i.params) |p| {
            const ty = if (p.ty) |t| try self.resolveType(t, &scope) else try self.mkType(.int_);
            const value = if (p.value) |v| evalConstInt(v) else null;
            try scope.symbols.put(self.gpa, p.name, .{
                .name = p.name,
                .kind = .{ .parameter = .{ .ty = ty, .value = value } },
                .span = p.span,
            });
        }
        for (i.ports) |p| {
            const ty = try self.resolveType(p.ty, &scope);
            try scope.symbols.put(self.gpa, p.name, .{
                .name = p.name,
                .kind = .{ .port = .{ .ty = ty, .dir = p.dir } },
                .span = p.span,
            });
        }
        for (i.body) |it| try self.checkModItem(it, &scope);
    }

    fn collectClass(self: *Sema, c: *ast.ClassDecl) !void {
        try self.classes.put(self.gpa, c.name, c);
        try self.global.symbols.put(self.gpa, c.name, .{
            .name = c.name,
            .kind = .{ .module = @ptrCast(c) },
            .span = c.span,
        });
    }

    fn checkClass(self: *Sema, c: *ast.ClassDecl) !void {
        var scope: Scope = .{ .parent = &self.global };
        defer scope.symbols.deinit(self.gpa);
        // Pull in fields from parent classes (single inheritance).
        var ancestor_opt: ?*ast.ClassDecl = if (c.parent) |pn| self.classes.get(pn) else null;
        while (ancestor_opt) |an| {
            for (an.members) |m| switch (m) {
                .field => |f| {
                    const ty = try self.resolveType(f.ty, &scope);
                    try scope.symbols.put(self.gpa, f.name, .{
                        .name = f.name,
                        .kind = .{ .variable = .{ .ty = ty, .mutable = true } },
                        .span = f.span,
                    });
                },
                else => {},
            };
            ancestor_opt = if (an.parent) |pn2| self.classes.get(pn2) else null;
        }
        // Insert `this`/`super` opaque names so method bodies don't error on them.
        const this_id = try self.arena.intern("this");
        try scope.symbols.put(self.gpa, this_id, .{
            .name = this_id,
            .kind = .{ .variable = .{ .ty = try self.mkType(.unknown), .mutable = false } },
            .span = c.span,
        });
        const super_id = try self.arena.intern("super");
        try scope.symbols.put(self.gpa, super_id, .{
            .name = super_id,
            .kind = .{ .variable = .{ .ty = try self.mkType(.unknown), .mutable = false } },
            .span = c.span,
        });
        // Insert `this` and members for method-body resolution
        for (c.members) |m| switch (m) {
            .field => |f| {
                const ty = try self.resolveType(f.ty, &scope);
                try scope.symbols.put(self.gpa, f.name, .{
                    .name = f.name,
                    .kind = .{ .variable = .{ .ty = ty, .mutable = true } },
                    .span = f.span,
                });
                if (f.init) |e| _ = try self.inferExpr(e, &scope);
            },
            else => {},
        };
        for (c.members) |m| switch (m) {
            .method, .constructor => |meth| {
                var inner: Scope = .{ .parent = &scope };
                defer inner.symbols.deinit(self.gpa);
                for (meth.params) |p| {
                    const ty = try self.resolveType(p.ty, &inner);
                    try inner.symbols.put(self.gpa, p.name, .{
                        .name = p.name,
                        .kind = .{ .variable = .{ .ty = ty, .mutable = false } },
                        .span = p.span,
                    });
                }
                try self.checkBlock(meth.body, &inner);
            },
            .constraint => |cb| {
                for (cb.items) |ci| try self.checkConstraintItem(ci, &scope);
            },
            else => {},
        };
    }

    fn checkConstraintItem(self: *Sema, ci: ast.ConstraintItem, scope: *Scope) anyerror!void {
        switch (ci) {
            .expr => |e| _ = try self.inferExpr(e, scope),
            .inside => |ins| {
                _ = try self.inferExpr(ins.target, scope);
                for (ins.ranges) |r| _ = try self.inferExpr(r, scope);
            },
            .if_ => |ifc| {
                _ = try self.inferExpr(ifc.cond, scope);
                for (ifc.body) |sub| try self.checkConstraintItem(sub, scope);
            },
        }
    }

    fn collectCovergroup(self: *Sema, cg: *ast.CovergroupDecl) !void {
        try self.covergroups.put(self.gpa, cg.name, cg);
        try self.global.symbols.put(self.gpa, cg.name, .{
            .name = cg.name,
            .kind = .{ .module = @ptrCast(cg) },
            .span = cg.span,
        });
    }

    fn collectPackage(self: *Sema, p: *ast.Package) !void {
        // Bring package items into the global scope (qualified by package name in codegen).
        for (p.items) |it| {
            switch (it) {
                .struct_decl => |s| try self.collectStruct(s),
                .enum_decl => |e| try self.collectEnum(e),
                .variant_decl => |v| try self.collectVariant(v),
                .fn_decl => |f| {
                    try self.fns.put(self.gpa, f.name, f);
                    try self.global.symbols.put(self.gpa, f.name, .{
                        .name = f.name,
                        .kind = .{ .fn_ = f },
                        .span = f.span,
                    });
                },
                .module => |m| {
                    try self.modules.put(self.gpa, m.name, m);
                    try self.global.symbols.put(self.gpa, m.name, .{
                        .name = m.name,
                        .kind = .{ .module = m },
                        .span = m.span,
                    });
                },
                .interface => |inf| try self.collectInterface(inf),
                .class => |c| try self.collectClass(c),
                .covergroup => |cg| try self.collectCovergroup(cg),
                .import, .package => {},
            }
        }
    }

    fn checkPackage(self: *Sema, p: *ast.Package) !void {
        for (p.items) |it| {
            switch (it) {
                .module => |m| try self.checkModule(m),
                .fn_decl => |f| try self.checkFn(f, &self.global),
                else => {},
            }
        }
    }

    fn collectStruct(self: *Sema, s: *ast.StructDecl) !void {
        var fields = try self.arena.allocator().alloc(types.FieldInfo, s.fields.len);
        for (s.fields, 0..) |f, i| {
            fields[i] = .{ .name = f.name, .ty = try self.resolveType(f.ty, &self.global) };
        }
        const info = try self.arena.create(types.StructInfo);
        info.* = .{ .name = s.name, .is_packed = s.is_packed, .fields = fields };
        try self.structs.put(self.gpa, s.name, info);
        try self.global.symbols.put(self.gpa, s.name, .{ .name = s.name, .kind = .{ .@"struct" = info }, .span = s.span });
    }

    fn collectEnum(self: *Sema, e: *ast.EnumDecl) !void {
        const base = if (e.base_ty) |t| try self.resolveType(t, &self.global) else try self.mkType(.int_);
        var members = try self.arena.allocator().alloc(types.EnumMemberInfo, e.members.len);
        var next_v: i64 = 0;
        for (e.members, 0..) |m, i| {
            const v: i64 = if (m.value) |vexpr| evalConstInt(vexpr) orelse next_v else next_v;
            members[i] = .{ .name = m.name, .value = v };
            next_v = v + 1;
        }
        const info = try self.arena.create(types.EnumInfo);
        info.* = .{ .name = e.name, .base = base, .members = members };
        try self.enums.put(self.gpa, e.name, info);
        try self.global.symbols.put(self.gpa, e.name, .{ .name = e.name, .kind = .{ .@"enum" = info }, .span = e.span });
        // Members also accessible at global scope as Enum::Member; store as global enum_member for short refs
        for (members) |m| {
            try self.global.symbols.put(self.gpa, m.name, .{
                .name = m.name,
                .kind = .{ .enum_member = .{ .@"enum" = info, .value = m.value } },
                .span = e.span,
            });
        }
    }

    fn collectVariant(self: *Sema, v: *ast.VariantDecl) !void {
        // Compute tag width and payload width
        const tag_w = types.nlog2(@intCast(v.cases.len));
        var max_payload: u32 = 0;
        var cases = try self.arena.allocator().alloc(types.VariantCaseInfo, v.cases.len);
        for (v.cases, 0..) |c, i| {
            var fields = try self.arena.allocator().alloc(types.VariantFieldInfo, c.fields.len);
            var off: u32 = 0;
            for (c.fields, 0..) |f, j| {
                const ty = try self.resolveType(f.ty, &self.global);
                const w = types.typeWidth(ty);
                fields[j] = .{ .name = f.name, .ty = ty, .width = w, .offset = off };
                off += w;
            }
            if (off > max_payload) max_payload = off;
            cases[i] = .{ .name = c.name, .tag = @intCast(i), .fields = fields, .is_named = c.is_named };
        }
        const info = try self.arena.create(types.VariantInfo);
        info.* = .{ .name = v.name, .cases = cases, .tag_width = tag_w, .payload_width = max_payload };
        try self.variants.put(self.gpa, v.name, info);
        try self.global.symbols.put(self.gpa, v.name, .{ .name = v.name, .kind = .{ .variant = info }, .span = v.span });
    }

    fn checkModule(self: *Sema, m: *ast.Module) !void {
        var scope: Scope = .{ .parent = &self.global };
        defer scope.symbols.deinit(self.gpa);
        // Generics → type parameters
        for (m.generics) |g| {
            const ty = try self.mkType(.{ .generic_param = g.name });
            try scope.symbols.put(self.gpa, g.name, .{
                .name = g.name,
                .kind = .{ .parameter = .{ .ty = ty, .value = null } },
                .span = g.span,
            });
        }
        for (m.params) |p| {
            const ty = if (p.ty) |t| try self.resolveType(t, &scope) else try self.mkType(.int_);
            const value = if (p.value) |v| evalConstInt(v) else null;
            try scope.symbols.put(self.gpa, p.name, .{
                .name = p.name,
                .kind = .{ .parameter = .{ .ty = ty, .value = value } },
                .span = p.span,
            });
        }
        for (m.ports) |p| {
            const ty = try self.resolveType(p.ty, &scope);
            try scope.symbols.put(self.gpa, p.name, .{
                .name = p.name,
                .kind = .{ .port = .{ .ty = ty, .dir = p.dir } },
                .span = p.span,
            });
        }
        // body
        for (m.body) |it| try self.checkModItem(it, &scope);
    }

    fn checkModItem(self: *Sema, it: ast.ModItem, scope: *Scope) anyerror!void {
        switch (it) {
            .var_decl => |vd| try self.declareVar(vd, scope),
            .assign => |a| {
                _ = try self.inferExpr(a.target, scope);
                _ = try self.inferExpr(a.value, scope);
            },
            .always => |ab| {
                for (ab.sensitivity) |s| _ = try self.inferExpr(s.signal, scope);
                try self.checkBlock(ab.body, scope);
            },
            .initial => |b| try self.checkBlock(b, scope),
            .instance => |inst| {
                // Verify module exists
                if (self.modules.get(inst.module_name) == null) {
                    try self.diags.err("E0200", inst.span, "unknown module '{s}'", .{self.arena.str(inst.module_name)});
                }
                for (inst.param_args) |a| _ = try self.inferExpr(a.value, scope);
                for (inst.port_args) |a| _ = try self.inferExpr(a.value, scope);
            },
            .fn_decl => |f| try self.checkFn(f, scope),
            .nested_module => |m| try self.checkModule(m),
            .typedef => |td| switch (td) {
                .struct_decl => |s| try self.collectStruct(s),
                .enum_decl => |e| try self.collectEnum(e),
                .variant_decl => |v| try self.collectVariant(v),
            },
            .generate => |g| try self.checkGenerate(g, scope),
            .import => {},
        }
    }

    fn checkGenerate(self: *Sema, g: *ast.GenerateBlock, scope: *Scope) anyerror!void {
        for (g.items) |it| try self.checkGenItem(it, scope);
    }

    fn checkGenItem(self: *Sema, it: ast.GenItem, scope: *Scope) anyerror!void {
        switch (it) {
            .if_ => |gi| {
                _ = try self.inferExpr(gi.cond, scope);
                try self.checkGenerate(gi.then_branch, scope);
                if (gi.else_branch) |eb| try self.checkGenerate(eb, scope);
            },
            .for_ => |gf| {
                _ = try self.inferExpr(gf.init, scope);
                _ = try self.inferExpr(gf.cond, scope);
                _ = try self.inferExpr(gf.step_value, scope);
                var inner: Scope = .{ .parent = scope };
                defer inner.symbols.deinit(self.gpa);
                const ty = try self.mkType(.int_);
                try inner.symbols.put(self.gpa, gf.iv_name, .{
                    .name = gf.iv_name,
                    .kind = .{ .variable = .{ .ty = ty, .mutable = true } },
                    .span = gf.span,
                });
                try self.checkGenerate(gf.body, &inner);
            },
            .mod_item => |mi| try self.checkModItem(mi, scope),
            .block => |b| try self.checkGenerate(b, scope),
        }
    }

    fn checkFn(self: *Sema, f: *ast.FnDecl, parent: *Scope) anyerror!void {
        var scope: Scope = .{ .parent = parent };
        defer scope.symbols.deinit(self.gpa);
        for (f.params) |p| {
            const ty = try self.resolveType(p.ty, &scope);
            try scope.symbols.put(self.gpa, p.name, .{
                .name = p.name,
                .kind = .{ .variable = .{ .ty = ty, .mutable = false } },
                .span = p.span,
            });
        }
        try self.checkBlock(f.body, &scope);
    }

    fn checkBlock(self: *Sema, b: *ast.Block, parent: *Scope) anyerror!void {
        var scope: Scope = .{ .parent = parent };
        defer scope.symbols.deinit(self.gpa);
        for (b.stmts) |s| try self.checkStmt(s, &scope);
    }

    fn checkStmt(self: *Sema, s: ast.Stmt, scope: *Scope) anyerror!void {
        switch (s) {
            .expr => |e| _ = try self.inferExpr(e, scope),
            .var_decl => |vd| try self.declareVar(vd, scope),
            .assign, .nb_assign => |a| {
                _ = try self.inferExpr(a.target, scope);
                _ = try self.inferExpr(a.value, scope);
            },
            .if_ => |is| {
                _ = try self.inferExpr(is.cond, scope);
                try self.checkBlock(is.then_branch, scope);
                if (is.else_branch) |eb| try self.checkBlock(eb, scope);
            },
            .case_ => |cs| {
                _ = try self.inferExpr(cs.scrutinee, scope);
                for (cs.arms) |a| {
                    for (a.values) |v| _ = try self.inferExpr(v, scope);
                    try self.checkBlock(a.body, scope);
                }
                if (cs.default) |d| try self.checkBlock(d, scope);
            },
            .match_ => |ms| try self.checkMatch(ms.scrutinee, ms.arms, scope, ms.span),
            .for_ => |fs| {
                var inner: Scope = .{ .parent = scope };
                defer inner.symbols.deinit(self.gpa);
                if (fs.init_decl) |vd| try self.declareVar(vd, &inner);
                if (fs.init_expr) |e| _ = try self.inferExpr(e, &inner);
                if (fs.cond) |c| _ = try self.inferExpr(c, &inner);
                if (fs.step) |st| _ = try self.inferExpr(st, &inner);
                try self.checkBlock(fs.body, &inner);
            },
            .while_ => |ws| {
                _ = try self.inferExpr(ws.cond, scope);
                try self.checkBlock(ws.body, scope);
            },
            .return_ => |rs| {
                if (rs.value) |v| _ = try self.inferExpr(v, scope);
            },
            .break_, .continue_, .skip => {},
            .block => |b| try self.checkBlock(b, scope),
            .yield_ => |v| {
                if (v) |e| _ = try self.inferExpr(e, scope);
            },
            .await_ => |e| _ = try self.inferExpr(e, scope),
            .delay => |d| {
                _ = try self.inferExpr(d.amount, scope);
                if (d.body) |b| try self.checkStmt(b.*, scope);
            },
            .forever_ => |fs| try self.checkBlock(fs.body, scope),
            .repeat_ => |rs| {
                _ = try self.inferExpr(rs.count, scope);
                try self.checkBlock(rs.body, scope);
            },
            .assert_ => |as| {
                _ = try self.inferExpr(as.cond, scope);
                if (as.msg) |m| _ = try self.inferExpr(m, scope);
            },
            .fork_ => |fk| {
                for (fk.branches) |b| try self.checkBlock(b, scope);
            },
            .wait_ => |e| _ = try self.inferExpr(e, scope),
            .disable_ => {},
        }
    }

    fn checkMatch(self: *Sema, scrut: *ast.Expr, arms: []ast.MatchArm, scope: *Scope, span: source.Span) !void {
        const t = try self.inferExpr(scrut, scope);
        for (arms) |a| {
            var inner: Scope = .{ .parent = scope };
            defer inner.symbols.deinit(self.gpa);
            try self.bindPattern(a.pattern, t, &inner);
            switch (a.body) {
                .block => |b| try self.checkBlock(b, &inner),
                .expr => |e| _ = try self.inferExpr(e, &inner),
                .stmt => |st| try self.checkStmt(st.*, &inner),
            }
        }
        // Exhaustiveness for variant types
        if (t.kind == .variant) {
            const vinfo = t.kind.variant;
            var seen = std.AutoHashMap(ast.StrId, void).init(self.gpa);
            defer seen.deinit();
            var has_wildcard = false;
            for (arms) |a| {
                switch (a.pattern.kind) {
                    .wildcard, .binding => has_wildcard = true,
                    .variant => |vp| {
                        const last = vp.path[vp.path.len - 1];
                        try seen.put(last, {});
                    },
                    else => {},
                }
            }
            if (!has_wildcard) {
                for (vinfo.cases) |c| {
                    if (!seen.contains(c.name)) {
                        try self.diags.err("E0210", span, "non-exhaustive match: case '{s}' not covered", .{self.arena.str(c.name)});
                    }
                }
            }
        }
    }

    fn bindPattern(self: *Sema, p: *ast.Pattern, scrut_ty: *types.Type, scope: *Scope) !void {
        switch (p.kind) {
            .wildcard => {},
            .binding => |n| {
                try scope.symbols.put(self.gpa, n, .{
                    .name = n,
                    .kind = .{ .variable = .{ .ty = scrut_ty, .mutable = false } },
                    .span = p.span,
                });
            },
            .int_lit => {},
            .variant => |vp| {
                if (scrut_ty.kind == .variant) {
                    const vinfo = scrut_ty.kind.variant;
                    const last = vp.path[vp.path.len - 1];
                    var found: ?*const types.VariantCaseInfo = null;
                    for (vinfo.cases) |*c| if (c.name == last) {
                        found = c;
                        break;
                    };
                    if (found) |c| {
                        for (vp.fields, 0..) |fp, i| {
                            // Determine field type
                            var ft: *types.Type = scrut_ty;
                            if (vp.is_named) {
                                if (fp.name) |fn_name| {
                                    for (c.fields) |f| if (f.name == fn_name) {
                                        ft = f.ty;
                                        break;
                                    };
                                }
                            } else if (i < c.fields.len) {
                                ft = c.fields[i].ty;
                            }
                            try self.bindPattern(fp.pattern, ft, scope);
                        }
                    }
                }
            },
            .tuple => |ps| for (ps) |sub| try self.bindPattern(sub, scrut_ty, scope),
        }
    }

    fn declareVar(self: *Sema, vd: ast.VarDecl, scope: *Scope) !void {
        var ty: *types.Type = if (vd.ty) |t| try self.resolveType(t, scope) else try self.mkType(.unknown);
        if (ty.kind == .unknown) {
            if (vd.init) |e| ty = try self.inferExpr(e, scope);
        } else if (vd.init) |e| {
            _ = try self.inferExpr(e, scope);
        }
        const mutable = switch (vd.kind) {
            .let_, .const_ => false,
            else => true,
        };
        try scope.symbols.put(self.gpa, vd.name, .{
            .name = vd.name,
            .kind = .{ .variable = .{ .ty = ty, .mutable = mutable } },
            .span = vd.span,
        });
    }

    pub fn resolveType(self: *Sema, te: *ast.TypeExpr, scope: *Scope) anyerror!*types.Type {
        return switch (te.kind) {
            .inferred => self.mkType(.unknown),
            .named => |n| blk: {
                const text = self.arena.str(n.name);
                const t: types.Type.Kind = if (std.mem.eql(u8, text, "logic")) .logic_
                    else if (std.mem.eql(u8, text, "bit")) .bit_
                    else if (std.mem.eql(u8, text, "wire")) .wire_
                    else if (std.mem.eql(u8, text, "reg")) .reg_
                    else if (std.mem.eql(u8, text, "int")) .int_
                    else if (std.mem.eql(u8, text, "uint")) .uint_
                    else if (std.mem.eql(u8, text, "longint")) .longint_
                    else if (std.mem.eql(u8, text, "byte")) .byte_
                    else if (std.mem.eql(u8, text, "real")) .real_
                    else if (std.mem.eql(u8, text, "bool")) .bool_
                    else if (std.mem.eql(u8, text, "string")) .string_
                    else .{ .named = n.name };
                if (@as(@typeInfo(types.Type.Kind).@"union".tag_type.?, t) == .named) {
                    if (scope.lookup(n.name)) |sym| {
                        switch (sym.kind) {
                            .@"struct" => |s| break :blk self.mkType(.{ .@"struct" = s }),
                            .@"enum" => |e| break :blk self.mkType(.{ .@"enum" = e }),
                            .variant => |v| break :blk self.mkType(.{ .variant = v }),
                            .type_alias => |ta| break :blk ta,
                            else => {},
                        }
                    }
                }
                break :blk self.mkType(t);
            },
            .vector => |v| {
                const elem = try self.resolveType(v.elem, scope);
                const msb = evalConstInt(v.msb) orelse 0;
                const lsb = evalConstInt(v.lsb) orelse 0;
                return self.mkType(.{ .vector = .{ .elem = elem, .msb = msb, .lsb = lsb } });
            },
            .array => |a| {
                const elem = try self.resolveType(a.elem, scope);
                const size: u32 = @intCast(evalConstInt(a.size) orelse 0);
                return self.mkType(.{ .array = .{ .elem = elem, .size = size } });
            },
            .optional => |inner| {
                const t = try self.resolveType(inner, scope);
                return self.mkType(.{ .optional = t });
            },
            .generic_inst => |gi| {
                // For now, generic instances (e.g., optional<T>) are resolved structurally
                if (gi.args.len == 1) {
                    const text = self.arena.str(gi.name);
                    if (std.mem.eql(u8, text, "optional")) {
                        const t = try self.resolveType(gi.args[0], scope);
                        return self.mkType(.{ .optional = t });
                    }
                }
                return self.mkType(.{ .named = gi.name });
            },
        };
    }

    pub fn inferExpr(self: *Sema, e: *ast.Expr, scope: *Scope) anyerror!*types.Type {
        return switch (e.kind) {
            .int_lit => self.mkType(.int_),
            .sized_lit => |sl| self.mkType(.{ .vector = .{
                .elem = try self.mkType(.logic_),
                .msb = @intCast(@as(i64, @intCast(sl.width)) - 1),
                .lsb = 0,
            } }),
            .real_lit => self.mkType(.real_),
            .string_lit => self.mkType(.string_),
            .char_lit => self.mkType(.byte_),
            .bool_lit => self.mkType(.bool_),
            .unsized_fill => self.mkType(.logic_),
            .ident => |n| blk: {
                if (scope.lookup(n)) |sym| {
                    break :blk switch (sym.kind) {
                        .variable => |vs| vs.ty,
                        .port => |ps| ps.ty,
                        .parameter => |ps| ps.ty,
                        .enum_member => |em| try self.mkType(.{ .@"enum" = em.@"enum" }),
                        .fn_ => try self.mkType(.unknown),
                        .module => try self.mkType(.unknown),
                        else => try self.mkType(.unknown),
                    };
                }
                const text = self.arena.str(n);
                if (text.len > 0 and text[0] == '$') break :blk try self.mkType(.unknown);
                if (std.mem.startsWith(u8, text, "__svpp_")) break :blk try self.mkType(.unknown);
                try self.diags.err("E0220", e.span, "undeclared identifier '{s}'", .{text});
                break :blk try self.mkType(.unknown);
            },
            .path => |p| blk: {
                if (p.len >= 2) {
                    if (scope.lookup(p[0])) |sym| {
                        switch (sym.kind) {
                            .@"enum" => |einfo| {
                                for (einfo.members) |m| if (m.name == p[1]) {
                                    break :blk try self.mkType(.{ .@"enum" = einfo });
                                };
                            },
                            .variant => |vinfo| {
                                _ = vinfo;
                                break :blk try self.mkType(.{ .variant = sym.kind.variant });
                            },
                            else => {},
                        }
                    }
                }
                break :blk try self.mkType(.unknown);
            },
            .binary => |b| {
                const lt = try self.inferExpr(b.lhs, scope);
                _ = try self.inferExpr(b.rhs, scope);
                return switch (b.op) {
                    .eq, .neq, .lt, .gt, .le, .ge, .land, .lor, .impl => try self.mkType(.bool_),
                    else => lt,
                };
            },
            .unary => |u| {
                const ut = try self.inferExpr(u.operand, scope);
                return switch (u.op) {
                    .lnot => try self.mkType(.bool_),
                    .redand, .redor, .redxor => try self.mkType(.logic_),
                    else => ut,
                };
            },
            .index => |ix| {
                const bt = try self.inferExpr(ix.base, scope);
                _ = try self.inferExpr(ix.idx, scope);
                if (bt.kind == .vector) {
                    return try self.mkType(.logic_);
                }
                if (bt.kind == .array) return bt.kind.array.elem;
                return try self.mkType(.unknown);
            },
            .slice => |sl| {
                const bt = try self.inferExpr(sl.base, scope);
                _ = try self.inferExpr(sl.msb, scope);
                _ = try self.inferExpr(sl.lsb, scope);
                return bt;
            },
            .field => |fld| {
                const bt = try self.inferExpr(fld.base, scope);
                if (bt.kind == .@"struct") {
                    for (bt.kind.@"struct".fields) |f| if (f.name == fld.name) return f.ty;
                }
                return try self.mkType(.unknown);
            },
            .qfield => |fld| {
                _ = try self.inferExpr(fld.base, scope);
                return try self.mkType(.unknown);
            },
            .call => |c| {
                _ = try self.inferExpr(c.callee, scope);
                for (c.args) |a| _ = try self.inferExpr(a, scope);
                if (c.callee.kind == .ident) {
                    const name = c.callee.kind.ident;
                    if (self.fns.get(name)) |f| {
                        if (f.ret_ty) |rt| return self.resolveType(rt, scope);
                    }
                }
                return try self.mkType(.unknown);
            },
            .cond => |co| {
                _ = try self.inferExpr(co.cond, scope);
                const a = try self.inferExpr(co.then_e, scope);
                _ = try self.inferExpr(co.else_e, scope);
                return a;
            },
            .coalesce => |c| {
                _ = try self.inferExpr(c.lhs, scope);
                return try self.inferExpr(c.rhs, scope);
            },
            .pipe => |p| {
                _ = p;
                return try self.mkType(.unknown);
            },
            .cast => |c| try self.resolveType(c.ty, scope),
            .concat => |xs| {
                for (xs) |x| _ = try self.inferExpr(x, scope);
                return try self.mkType(.logic_);
            },
            .repl => |r| {
                _ = try self.inferExpr(r.count, scope);
                _ = try self.inferExpr(r.value, scope);
                return try self.mkType(.logic_);
            },
            .struct_lit => |sl| {
                for (sl.fields) |f| _ = try self.inferExpr(f.value, scope);
                return try self.mkType(.unknown);
            },
            .array_lit => |xs| {
                for (xs) |x| _ = try self.inferExpr(x, scope);
                return try self.mkType(.unknown);
            },
            .variant_lit => |vl| {
                for (vl.fields) |a| _ = try self.inferExpr(a.value, scope);
                return try self.mkType(.unknown);
            },
            .some => |inner| {
                const it = try self.inferExpr(inner, scope);
                return try self.mkType(.{ .optional = it });
            },
            .none => try self.mkType(.unknown),
            .match => |m| {
                try self.checkMatch(m.scrutinee, m.arms, scope, e.span);
                return try self.mkType(.unknown);
            },
            .paren => |p| try self.inferExpr(p, scope),
        };
    }
};

pub fn evalConstInt(e: *ast.Expr) ?i64 {
    return switch (e.kind) {
        .int_lit => |il| @intCast(il.value),
        .sized_lit => |sl| @intCast(sl.value),
        .bool_lit => |b| if (b) @as(i64, 1) else @as(i64, 0),
        .paren => |p| evalConstInt(p),
        .call => |c| blk: {
            // Evaluate $-builtins on constant args: $clog2, $bits, $signed, $unsigned, $countones.
            if (c.callee.kind == .ident) {
                // We can't access the arena here, but the ident encodes the source bytes.
                // Builtins are instead handled in inferExpr; const-fold them via the simulator.
            }
            break :blk null;
        },
        .unary => |u| switch (u.op) {
            .minus => if (evalConstInt(u.operand)) |v| -v else null,
            .plus => evalConstInt(u.operand),
            .lnot => if (evalConstInt(u.operand)) |v| @as(i64, if (v == 0) 1 else 0) else null,
            .bnot => if (evalConstInt(u.operand)) |v| ~v else null,
            else => null,
        },
        .binary => |b| {
            const l = evalConstInt(b.lhs) orelse return null;
            const r = evalConstInt(b.rhs) orelse return null;
            return switch (b.op) {
                .add => l + r,
                .sub => l - r,
                .mul => l * r,
                .div => if (r == 0) null else @divTrunc(l, r),
                .mod => if (r == 0) null else @rem(l, r),
                .band => l & r,
                .bor => l | r,
                .bxor => l ^ r,
                .shl, .ashl => l << @as(u6, @intCast(@min(r, 63))),
                .shr, .ashr => l >> @as(u6, @intCast(@min(r, 63))),
                .eq => @as(i64, if (l == r) 1 else 0),
                .neq => @as(i64, if (l != r) 1 else 0),
                .lt => @as(i64, if (l < r) 1 else 0),
                .gt => @as(i64, if (l > r) 1 else 0),
                .le => @as(i64, if (l <= r) 1 else 0),
                .ge => @as(i64, if (l >= r) 1 else 0),
                .land => @as(i64, if (l != 0 and r != 0) 1 else 0),
                .lor => @as(i64, if (l != 0 or r != 0) 1 else 0),
                .pow => blk: {
                    if (r < 0) break :blk null;
                    var acc: i64 = 1;
                    var k: i64 = 0;
                    while (k < r) : (k += 1) acc *= l;
                    break :blk acc;
                },
                .impl => @as(i64, if (l == 0 or r != 0) 1 else 0),
            };
        },
        else => null,
    };
}
