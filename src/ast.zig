//! Abstract syntax tree for SystemVerilog++.
const std = @import("std");
const source = @import("source.zig");

pub const StrId = u32; // index into a string interning pool

pub const NodeId = u32;

pub const Unit = struct {
    items: []Item,
    span: source.Span,
};

pub const Item = union(enum) {
    module: *Module,
    variant_decl: *VariantDecl,
    struct_decl: *StructDecl,
    enum_decl: *EnumDecl,
    fn_decl: *FnDecl,
    import: Import,
    package: *Package,
    interface: *Interface,
    class: *ClassDecl,
    covergroup: *CovergroupDecl,
};

pub const Interface = struct {
    is_pub: bool,
    name: StrId,
    params: []ParamDecl,
    ports: []Port,
    body: []ModItem,
    modports: []Modport,
    span: source.Span,
};

pub const Modport = struct {
    name: StrId,
    items: []ModportItem,
    span: source.Span,
};

pub const ModportItem = struct {
    dir: PortDir,
    name: StrId,
    span: source.Span,
};

pub const ClassDecl = struct {
    is_pub: bool,
    is_virtual: bool,
    name: StrId,
    parent: ?StrId,
    parent_args: []*Expr,
    members: []ClassMember,
    span: source.Span,
};

pub const ClassMember = union(enum) {
    field: ClassField,
    method: ClassMethod,
    constructor: ClassMethod,
    constraint: ConstraintBlock,
    covergroup_inst: *CovergroupDecl,
};

pub const Access = enum { public, local, protected };

pub const RandKind = enum { none, rand, randc };

pub const ClassField = struct {
    access: Access,
    is_static: bool,
    rand_kind: RandKind,
    name: StrId,
    ty: *TypeExpr,
    init: ?*Expr,
    span: source.Span,
};

pub const ClassMethod = struct {
    access: Access,
    is_virtual: bool,
    is_static: bool,
    is_task: bool,
    name: StrId,
    params: []FnParam,
    ret_ty: ?*TypeExpr,
    body: *Block,
    span: source.Span,
};

pub const ConstraintBlock = struct {
    name: StrId,
    items: []ConstraintItem,
    span: source.Span,
};

pub const ConstraintItem = union(enum) {
    expr: *Expr,
    inside: ConstraintInside,
    if_: ConstraintIf,
};

pub const ConstraintInside = struct {
    target: *Expr,
    ranges: []*Expr, // each range is either a literal or a [lo:hi] slice expr
    span: source.Span,
};

pub const ConstraintIf = struct {
    cond: *Expr,
    body: []ConstraintItem,
    span: source.Span,
};

pub const CovergroupDecl = struct {
    is_pub: bool,
    name: StrId,
    coverpoints: []Coverpoint,
    span: source.Span,
};

pub const Coverpoint = struct {
    name: StrId,
    target: *Expr,
    bins: []BinSpec,
    span: source.Span,
};

pub const BinSpec = struct {
    name: StrId,
    kind: BinKind,
    ranges: []BinRange,
    span: source.Span,
};

pub const BinKind = enum { hit, illegal, ignore };

pub const BinRange = union(enum) {
    single: i64,
    range: struct { lo: i64, hi: i64 },
    expr: *Expr,
};

pub const Package = struct {
    is_pub: bool,
    name: StrId,
    items: []Item,
    span: source.Span,
};

pub const Import = struct {
    path: StrId,
    alias: ?StrId,
    span: source.Span,
};

pub const Module = struct {
    is_pub: bool,
    name: StrId,
    generics: []GenericParam,
    params: []ParamDecl,
    ports: []Port,
    body: []ModItem,
    span: source.Span,
};

pub const GenericParam = struct {
    name: StrId,
    ty: ?*TypeExpr, // null = type parameter
    default: ?*Expr,
    span: source.Span,
};

pub const ParamDecl = struct {
    is_local: bool,
    name: StrId,
    ty: ?*TypeExpr,
    value: ?*Expr,
    span: source.Span,
};

pub const PortDir = enum { input, output, inout };

pub const Port = struct {
    dir: PortDir,
    name: StrId,
    ty: *TypeExpr,
    default: ?*Expr,
    span: source.Span,
};

pub const ModItem = union(enum) {
    var_decl: VarDecl,
    assign: AssignStmt,
    always: AlwaysBlock,
    initial: *Block,
    instance: Instance,
    fn_decl: *FnDecl,
    nested_module: *Module,
    typedef: TypedefItem,
    generate: *GenerateBlock,
    import: Import,
};

pub const GenerateBlock = struct {
    items: []GenItem,
    span: source.Span,
};

pub const GenItem = union(enum) {
    if_: GenIf,
    for_: GenFor,
    mod_item: ModItem,
    block: *GenerateBlock,
};

pub const GenIf = struct {
    cond: *Expr,
    then_branch: *GenerateBlock,
    else_branch: ?*GenerateBlock,
    span: source.Span,
};

pub const GenFor = struct {
    iv_name: StrId,
    init: *Expr,
    cond: *Expr,
    step_lhs: StrId,
    step_value: *Expr,
    body: *GenerateBlock,
    label: ?StrId,
    span: source.Span,
};

pub const TypedefItem = union(enum) {
    variant_decl: *VariantDecl,
    struct_decl: *StructDecl,
    enum_decl: *EnumDecl,
};

pub const VarKind = enum { let_, var_, const_, logic_, wire_, reg_, bit_ };

pub const VarDecl = struct {
    kind: VarKind,
    name: StrId,
    ty: ?*TypeExpr,
    init: ?*Expr,
    span: source.Span,
};

pub const AssignStmt = struct {
    target: *Expr,
    value: *Expr,
    span: source.Span,
};

pub const AlwaysKind = enum { always, always_ff, always_comb, always_latch };

pub const AlwaysBlock = struct {
    kind: AlwaysKind,
    sensitivity: []SensitivityItem,
    body: *Block,
    span: source.Span,
};

pub const EdgeKind = enum { posedge, negedge, level };

pub const SensitivityItem = struct {
    edge: EdgeKind,
    signal: *Expr,
    span: source.Span,
};

pub const Instance = struct {
    module_name: StrId,
    inst_name: StrId,
    generic_args: []*Expr,
    param_args: []NamedArg,
    port_args: []NamedArg,
    span: source.Span,
};

pub const NamedArg = struct {
    name: ?StrId,
    value: *Expr,
    span: source.Span,
};

pub const FnDecl = struct {
    is_pub: bool,
    name: StrId,
    params: []FnParam,
    ret_ty: ?*TypeExpr,
    body: *Block,
    span: source.Span,
};

pub const FnParam = struct {
    name: StrId,
    ty: *TypeExpr,
    span: source.Span,
};

pub const VariantDecl = struct {
    is_pub: bool,
    name: StrId,
    cases: []VariantCase,
    span: source.Span,
};

pub const VariantCase = struct {
    name: StrId,
    fields: []VariantField, // empty if pure tag
    is_named: bool, // true if uses { name: ty } form
    span: source.Span,
};

pub const VariantField = struct {
    name: ?StrId, // null for positional
    ty: *TypeExpr,
    span: source.Span,
};

pub const StructDecl = struct {
    is_pub: bool,
    name: StrId,
    is_packed: bool,
    fields: []StructField,
    span: source.Span,
};

pub const StructField = struct {
    name: StrId,
    ty: *TypeExpr,
    span: source.Span,
};

pub const EnumDecl = struct {
    is_pub: bool,
    name: StrId,
    base_ty: ?*TypeExpr,
    members: []EnumMember,
    span: source.Span,
};

pub const EnumMember = struct {
    name: StrId,
    value: ?*Expr,
    span: source.Span,
};

// ---------- Types ----------

pub const TypeExpr = struct {
    kind: TypeKind,
    span: source.Span,
};

pub const TypeKind = union(enum) {
    named: NamedType,
    vector: VectorType,
    array: ArrayType,
    optional: *TypeExpr,
    generic_inst: GenericInst,
    inferred,
};

pub const NamedType = struct {
    name: StrId,
    signed: bool = false,
};

pub const VectorType = struct {
    elem: *TypeExpr,
    msb: *Expr,
    lsb: *Expr,
};

pub const ArrayType = struct {
    elem: *TypeExpr,
    size: *Expr,
};

pub const GenericInst = struct {
    name: StrId,
    args: []*TypeExpr,
};

// ---------- Statements ----------

pub const Block = struct {
    stmts: []Stmt,
    span: source.Span,
};

pub const Stmt = union(enum) {
    expr: *Expr,
    var_decl: VarDecl,
    assign: AssignStmt,
    nb_assign: AssignStmt,
    if_: IfStmt,
    case_: CaseStmt,
    match_: MatchStmt,
    for_: ForStmt,
    while_: WhileStmt,
    return_: ReturnStmt,
    break_: source.Span,
    continue_: source.Span,
    block: *Block,
    skip: source.Span,
    yield_: ?*Expr,
    await_: *Expr,
    delay: DelayStmt,
    forever_: ForeverStmt,
    repeat_: RepeatStmt,
    assert_: AssertStmt,
    fork_: ForkStmt,
    wait_: *Expr,
    disable_: StrId,
};

pub const ForkStmt = struct {
    branches: []*Block,
    join: JoinKind,
    span: source.Span,
};

pub const JoinKind = enum { join, join_none, join_any };

pub const DelayStmt = struct { amount: *Expr, body: ?*Stmt, span: source.Span };
pub const ForeverStmt = struct { body: *Block, span: source.Span };
pub const RepeatStmt = struct { count: *Expr, body: *Block, span: source.Span };
pub const AssertStmt = struct {
    cond: *Expr,
    msg: ?*Expr,
    severity: AssertSeverity,
    span: source.Span,
};
pub const AssertSeverity = enum { @"error", warning, fatal, info };

pub const IfStmt = struct {
    cond: *Expr,
    then_branch: *Block,
    else_branch: ?*Block,
    span: source.Span,
};

pub const CaseStmt = struct {
    scrutinee: *Expr,
    arms: []CaseArm,
    default: ?*Block,
    span: source.Span,
};

pub const CaseArm = struct {
    values: []*Expr,
    body: *Block,
    span: source.Span,
};

pub const MatchStmt = struct {
    scrutinee: *Expr,
    arms: []MatchArm,
    span: source.Span,
};

pub const MatchArm = struct {
    pattern: *Pattern,
    body: MatchBody,
    span: source.Span,
};

pub const MatchBody = union(enum) {
    block: *Block,
    expr: *Expr,
    stmt: *Stmt,
};

pub const Pattern = struct {
    kind: PatternKind,
    span: source.Span,
};

pub const PatternKind = union(enum) {
    wildcard,
    binding: StrId,
    int_lit: i64,
    variant: VariantPattern,
    tuple: []*Pattern,
};

pub const VariantPattern = struct {
    path: []StrId, // e.g., Op::Add or Add
    fields: []FieldPattern,
    is_named: bool,
};

pub const FieldPattern = struct {
    name: ?StrId, // null = positional
    pattern: *Pattern,
    span: source.Span,
};

pub const ForStmt = struct {
    init_decl: ?VarDecl,
    init_expr: ?*Expr,
    cond: ?*Expr,
    step: ?*Expr,
    body: *Block,
    span: source.Span,
};

pub const WhileStmt = struct {
    cond: *Expr,
    body: *Block,
    span: source.Span,
};

pub const ReturnStmt = struct {
    value: ?*Expr,
    span: source.Span,
};

// ---------- Expressions ----------

pub const Expr = struct {
    kind: ExprKind,
    span: source.Span,
};

pub const ExprKind = union(enum) {
    int_lit: IntLit,
    sized_lit: SizedLit,
    real_lit: f64,
    string_lit: StrId,
    char_lit: u8,
    bool_lit: bool,
    unsized_fill: UnsizedFill,
    ident: StrId,
    path: []StrId,
    binary: Binary,
    unary: Unary,
    index: Index,
    slice: Slice,
    field: Field,
    qfield: Field, // ?. operator
    call: Call,
    cond: Cond, // ternary ?:
    coalesce: Coalesce, // ?:
    pipe: Pipe, // |>
    cast: Cast,
    concat: []*Expr, // {a, b, c}
    repl: Repl, // {N{x}}
    struct_lit: StructLit,
    array_lit: []*Expr,
    variant_lit: VariantLit,
    some: *Expr,
    none: void,
    match: MatchExpr,
    paren: *Expr,
};

pub const IntLit = struct { value: i128, raw: []const u8 };
pub const SizedLit = struct { width: u32, value: u128, has_xz: bool, raw: []const u8 };
pub const UnsizedFill = enum { zero, one, x, z };

pub const Binary = struct { op: BinOp, lhs: *Expr, rhs: *Expr };
pub const BinOp = enum {
    add, sub, mul, div, mod, pow,
    band, bor, bxor, shl, shr, ashl, ashr,
    eq, neq, lt, gt, le, ge, land, lor,
    impl, // ==>
};
pub const Unary = struct { op: UnOp, operand: *Expr };
pub const UnOp = enum { plus, minus, lnot, bnot, redand, redor, redxor };

pub const Index = struct { base: *Expr, idx: *Expr };
pub const Slice = struct { base: *Expr, msb: *Expr, lsb: *Expr };
pub const Field = struct { base: *Expr, name: StrId };
pub const Call = struct { callee: *Expr, args: []*Expr };
pub const Cond = struct { cond: *Expr, then_e: *Expr, else_e: *Expr };
pub const Coalesce = struct { lhs: *Expr, rhs: *Expr };
pub const Pipe = struct { lhs: *Expr, callee: *Expr, args: []*Expr };
pub const Cast = struct { ty: *TypeExpr, expr: *Expr };
pub const Repl = struct { count: *Expr, value: *Expr };
pub const StructLit = struct { name: ?StrId, fields: []StructLitField };
pub const StructLitField = struct { name: StrId, value: *Expr, span: source.Span };
pub const VariantLit = struct {
    path: []StrId,
    fields: []NamedArg, // positional has name == null
    is_named: bool,
};
pub const MatchExpr = struct { scrutinee: *Expr, arms: []MatchArm };

// ---------- Arena helpers ----------

pub const Arena = struct {
    arena: std.heap.ArenaAllocator,
    strings: std.StringHashMapUnmanaged(StrId) = .{},
    string_table: std.ArrayListUnmanaged([]const u8) = .{},

    pub fn init(gpa: std.mem.Allocator) Arena {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Arena) void {
        const gpa = self.arena.child_allocator;
        self.strings.deinit(gpa);
        self.string_table.deinit(gpa);
        self.arena.deinit();
    }

    pub fn allocator(self: *Arena) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn intern(self: *Arena, s: []const u8) !StrId {
        const gpa = self.arena.child_allocator;
        const gop = try self.strings.getOrPut(gpa, s);
        if (!gop.found_existing) {
            const dup = try self.allocator().dupe(u8, s);
            gop.key_ptr.* = dup;
            gop.value_ptr.* = @intCast(self.string_table.items.len);
            try self.string_table.append(gpa, dup);
        }
        return gop.value_ptr.*;
    }

    pub fn str(self: *const Arena, id: StrId) []const u8 {
        return self.string_table.items[id];
    }

    pub fn create(self: *Arena, comptime T: type) !*T {
        return self.allocator().create(T);
    }

    pub fn dupeSlice(self: *Arena, comptime T: type, items: []const T) ![]T {
        const out = try self.allocator().alloc(T, items.len);
        @memcpy(out, items);
        return out;
    }
};
