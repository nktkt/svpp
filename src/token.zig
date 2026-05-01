//! Tokens for SystemVerilog++.
const std = @import("std");
const source = @import("source.zig");

pub const Kind = enum {
    // literals
    ident,
    int_lit, // 42
    sized_lit, // 8'hFF, 16'b1010, 12'd123
    real_lit,
    string_lit,
    char_lit,
    unsized_fill, // '0 '1 'x 'z

    // punctuation
    lparen, rparen, lbrace, rbrace, lbrack, rbrack,
    comma, semi, colon, dcolon, dot, qmark, at, hash, dollar, tick,

    // operators
    assign, // =
    nbassign, // <=  (also le; disambiguated by parser context — same token)
    plus, minus, star, slash, percent, starstar,
    amp, pipe, caret, tilde, bang,
    ampamp, pipepipe,
    eq, neq, lt, gt, le, ge,
    shl, shr, ashl, ashr,
    arrow, // =>
    fatarrow_impl, // ==>
    pipe_fwd, // |>
    qdot, // ?.
    qcolon, // ?: (svpp coalesce). Standalone ?: in conditional uses qmark + colon.

    // keywords (SV)
    kw_module, kw_endmodule, kw_input, kw_output, kw_inout,
    kw_logic, kw_bit, kw_reg, kw_wire, kw_byte, kw_int, kw_longint, kw_uint, kw_real, kw_bool, kw_string,
    kw_parameter, kw_localparam,
    kw_always, kw_always_ff, kw_always_comb, kw_always_latch,
    kw_posedge, kw_negedge,
    kw_if, kw_else, kw_case, kw_endcase, kw_default,
    kw_for, kw_while, kw_do,
    kw_begin, kw_end,
    kw_assign, kw_initial, kw_return, kw_break, kw_continue,
    kw_signed, kw_unsigned,
    // svpp keywords
    kw_fn, kw_let, kw_var, kw_const,
    kw_enum, kw_struct, kw_union, kw_variant, kw_packed,
    kw_match,
    kw_generic, kw_where, kw_trait, kw_impl,
    kw_pub, kw_import, kw_as,
    kw_optional, kw_some, kw_none,
    kw_coroutine, kw_yield, kw_await,
    kw_pipeline, kw_stage,
    kw_assert, kw_assume, kw_cover, kw_property, kw_sequence,
    kw_in, kw_out,
    kw_true, kw_false,
    kw_skip,
    kw_virtual,
    // 2.0 additions
    kw_package, kw_endpackage,
    kw_generate, kw_endgenerate, kw_genvar,
    kw_typedef,
    kw_forever, kw_repeat,
    // 3.0 additions
    kw_interface, kw_endinterface, kw_modport,
    kw_class, kw_endclass, kw_extends, kw_new, kw_super, kw_this,
    kw_local, kw_protected, kw_static, kw_automatic,
    kw_rand, kw_randc, kw_constraint, kw_inside, kw_dist,
    kw_covergroup, kw_endgroup, kw_coverpoint, kw_bins, kw_illegal_bins, kw_ignore_bins,
    kw_fork, kw_join, kw_join_none, kw_join_any, kw_wait, kw_disable,
    kw_function, kw_endfunction, kw_task, kw_endtask, kw_void, kw_null,

    // misc
    eof,
    invalid,
};

pub const Token = struct {
    kind: Kind,
    span: source.Span,
};

pub const keyword_map = std.StaticStringMap(Kind).initComptime(.{
    .{ "module", .kw_module },          .{ "endmodule", .kw_endmodule },
    .{ "input", .kw_input },            .{ "output", .kw_output },
    .{ "inout", .kw_inout },            .{ "logic", .kw_logic },
    .{ "bit", .kw_bit },                .{ "reg", .kw_reg },
    .{ "wire", .kw_wire },              .{ "byte", .kw_byte },
    .{ "int", .kw_int },                .{ "longint", .kw_longint },
    .{ "uint", .kw_uint },              .{ "real", .kw_real },
    .{ "bool", .kw_bool },              .{ "string", .kw_string },
    .{ "parameter", .kw_parameter },    .{ "localparam", .kw_localparam },
    .{ "always", .kw_always },          .{ "always_ff", .kw_always_ff },
    .{ "always_comb", .kw_always_comb },.{ "always_latch", .kw_always_latch },
    .{ "posedge", .kw_posedge },        .{ "negedge", .kw_negedge },
    .{ "if", .kw_if },                  .{ "else", .kw_else },
    .{ "case", .kw_case },              .{ "endcase", .kw_endcase },
    .{ "default", .kw_default },
    .{ "for", .kw_for },                .{ "while", .kw_while },
    .{ "do", .kw_do },                  .{ "begin", .kw_begin },
    .{ "end", .kw_end },                .{ "assign", .kw_assign },
    .{ "initial", .kw_initial },        .{ "return", .kw_return },
    .{ "break", .kw_break },            .{ "continue", .kw_continue },
    .{ "signed", .kw_signed },          .{ "unsigned", .kw_unsigned },
    .{ "fn", .kw_fn },                  .{ "let", .kw_let },
    .{ "var", .kw_var },                .{ "const", .kw_const },
    .{ "enum", .kw_enum },              .{ "struct", .kw_struct },
    .{ "union", .kw_union },            .{ "variant", .kw_variant },
    .{ "packed", .kw_packed },          .{ "match", .kw_match },
    .{ "generic", .kw_generic },        .{ "where", .kw_where },
    .{ "trait", .kw_trait },            .{ "impl", .kw_impl },
    .{ "pub", .kw_pub },                .{ "import", .kw_import },
    .{ "as", .kw_as },                  .{ "optional", .kw_optional },
    .{ "some", .kw_some },              .{ "none", .kw_none },
    .{ "coroutine", .kw_coroutine },    .{ "yield", .kw_yield },
    .{ "await", .kw_await },            .{ "pipeline", .kw_pipeline },
    .{ "stage", .kw_stage },            .{ "assert", .kw_assert },
    .{ "assume", .kw_assume },          .{ "cover", .kw_cover },
    .{ "property", .kw_property },      .{ "sequence", .kw_sequence },
    .{ "in", .kw_in },                  .{ "out", .kw_out },
    .{ "true", .kw_true },              .{ "false", .kw_false },
    .{ "skip", .kw_skip },              .{ "virtual", .kw_virtual },
    .{ "package", .kw_package },        .{ "endpackage", .kw_endpackage },
    .{ "generate", .kw_generate },      .{ "endgenerate", .kw_endgenerate },
    .{ "genvar", .kw_genvar },          .{ "typedef", .kw_typedef },
    .{ "forever", .kw_forever },        .{ "repeat", .kw_repeat },
    // 3.0
    .{ "interface", .kw_interface },    .{ "endinterface", .kw_endinterface },
    .{ "modport", .kw_modport },
    .{ "class", .kw_class },            .{ "endclass", .kw_endclass },
    .{ "extends", .kw_extends },        .{ "new", .kw_new },
    .{ "super", .kw_super },            .{ "this", .kw_this },
    .{ "local", .kw_local },            .{ "protected", .kw_protected },
    .{ "static", .kw_static },          .{ "automatic", .kw_automatic },
    .{ "rand", .kw_rand },              .{ "randc", .kw_randc },
    .{ "constraint", .kw_constraint },  .{ "inside", .kw_inside },
    .{ "dist", .kw_dist },
    .{ "covergroup", .kw_covergroup },  .{ "endgroup", .kw_endgroup },
    .{ "coverpoint", .kw_coverpoint },  .{ "bins", .kw_bins },
    .{ "illegal_bins", .kw_illegal_bins }, .{ "ignore_bins", .kw_ignore_bins },
    .{ "fork", .kw_fork },              .{ "join", .kw_join },
    .{ "join_none", .kw_join_none },    .{ "join_any", .kw_join_any },
    .{ "wait", .kw_wait },              .{ "disable", .kw_disable },
    .{ "function", .kw_function },      .{ "endfunction", .kw_endfunction },
    .{ "task", .kw_task },              .{ "endtask", .kw_endtask },
    .{ "void", .kw_void },              .{ "null", .kw_null },
});

pub fn kindName(k: Kind) []const u8 {
    return @tagName(k);
}
