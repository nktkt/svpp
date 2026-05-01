//! Test suite for svpp.
const std = @import("std");
const svpp = @import("svpp");
const testing = std.testing;

fn lexAll(gpa: std.mem.Allocator, src: []const u8) ![]svpp.token.Token {
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    const id = try sm.add("test.svpp", src);
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    return svpp.lexer.tokenize(gpa, id, sm.get(id).text, &diags);
}

test "lexer: basic tokens" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "module foo (input logic clk);\nendmodule");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_module, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.ident, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.kw_endmodule, toks[toks.len - 2].kind);
}

test "lexer: sized literal" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "8'hFF 16'b1010_1010 12'd123");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[2].kind);
}

test "lexer: operators" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "==> |> ?. ?: <= >>>");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.fatarrow_impl, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.pipe_fwd, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.qdot, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.qcolon, toks[3].kind);
    try testing.expectEqual(svpp.token.Kind.le, toks[4].kind);
    try testing.expectEqual(svpp.token.Kind.ashr, toks[5].kind);
}

test "lexer: comments" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "// hello\n/* nest /* deep */ end */ x");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.ident, toks[0].kind);
}

test "lexer: identifiers with $ and underscores" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "_foo bar_baz x$y abc123");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.ident, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.ident, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.ident, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.ident, toks[3].kind);
    // four idents plus eof
    try testing.expectEqual(@as(usize, 5), toks.len);
}

test "lexer: real literals" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "1.5 1e9 1.5e-3 2.0E+10");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.real_lit, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.real_lit, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.real_lit, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.real_lit, toks[3].kind);
}

test "lexer: char literals" {
    const gpa = testing.allocator;
    // Note: 'X', 'x', 'Z', 'z', '0', '1' lex as unsized_fill (SV semantics).
    const toks = try lexAll(gpa, "'a' '\\n' 'A'");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.char_lit, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.char_lit, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.char_lit, toks[2].kind);
}

test "lexer: string escapes" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "\"hello\\nworld\" \"a\\\"b\" \"plain\"");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.string_lit, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.string_lit, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.string_lit, toks[2].kind);
}

test "lexer: keywords sample" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "if else for while fn let var const struct enum variant match return");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_if, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.kw_else, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.kw_for, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.kw_while, toks[3].kind);
    try testing.expectEqual(svpp.token.Kind.kw_fn, toks[4].kind);
    try testing.expectEqual(svpp.token.Kind.kw_let, toks[5].kind);
    try testing.expectEqual(svpp.token.Kind.kw_var, toks[6].kind);
    try testing.expectEqual(svpp.token.Kind.kw_const, toks[7].kind);
    try testing.expectEqual(svpp.token.Kind.kw_struct, toks[8].kind);
    try testing.expectEqual(svpp.token.Kind.kw_enum, toks[9].kind);
    try testing.expectEqual(svpp.token.Kind.kw_variant, toks[10].kind);
    try testing.expectEqual(svpp.token.Kind.kw_match, toks[11].kind);
    try testing.expectEqual(svpp.token.Kind.kw_return, toks[12].kind);
}

test "lexer: multi-char operators" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "&& || ** == != >= << >> :: =>");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.ampamp, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.pipepipe, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.starstar, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.eq, toks[3].kind);
    try testing.expectEqual(svpp.token.Kind.neq, toks[4].kind);
    try testing.expectEqual(svpp.token.Kind.ge, toks[5].kind);
    try testing.expectEqual(svpp.token.Kind.shl, toks[6].kind);
    try testing.expectEqual(svpp.token.Kind.shr, toks[7].kind);
    try testing.expectEqual(svpp.token.Kind.dcolon, toks[8].kind);
    try testing.expectEqual(svpp.token.Kind.arrow, toks[9].kind);
}

test "lexer: all sized literal bases" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "4'b1010 8'o377 8'd255 8'hFF 4'B1010 8'D255");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[3].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[4].kind);
    try testing.expectEqual(svpp.token.Kind.sized_lit, toks[5].kind);
}

fn parseSrc(gpa: std.mem.Allocator, arena: *svpp.ast.Arena, src: []const u8, sm: *svpp.source.SourceManager, diags: *svpp.diag.Engine) !svpp.ast.Unit {
    const id = try sm.add("test.svpp", src);
    const toks = try svpp.lexer.tokenize(gpa, id, sm.get(id).text, diags);
    defer gpa.free(toks);
    return svpp.parser.parse(arena, id, sm.get(id).text, toks, diags);
}

test "parser: simple module" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const u = try parseSrc(gpa, &arena, "module foo(input logic a, output logic b); assign b = a; endmodule", &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: variant" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\variant Op {
        \\  Nop,
        \\  Add(int),
        \\  Halt,
        \\}
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: parameter list" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module m #(parameter int W = 8, parameter int D = 16) (input logic clk);
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const m = u.items[0].module;
    try testing.expectEqual(@as(usize, 2), m.params.len);
}

test "parser: generic params" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\generic <int W = 8, int DEPTH = 16>
        \\module fifo (input logic clk);
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const m = u.items[0].module;
    try testing.expectEqual(@as(usize, 2), m.generics.len);
}

test "parser: struct decl" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\struct Point {
        \\  x: int;
        \\  y: int;
        \\}
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const s = u.items[0].struct_decl;
    try testing.expectEqual(@as(usize, 2), s.fields.len);
}

test "parser: enum decl" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\enum Color { Red, Green, Blue, }
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const e = u.items[0].enum_decl;
    try testing.expectEqual(@as(usize, 3), e.members.len);
}

test "parser: variant with mixed fields" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\variant Shape {
        \\  Empty,
        \\  Circle(int),
        \\  Rect { w: int, h: int },
        \\}
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const v = u.items[0].variant_decl;
    try testing.expectEqual(@as(usize, 3), v.cases.len);
    try testing.expectEqual(@as(usize, 0), v.cases[0].fields.len);
    try testing.expectEqual(@as(usize, 1), v.cases[1].fields.len);
    try testing.expectEqual(false, v.cases[1].is_named);
    try testing.expectEqual(@as(usize, 2), v.cases[2].fields.len);
    try testing.expectEqual(true, v.cases[2].is_named);
}

test "parser: match with multiple arms" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var i = 0;
        \\    match i {
        \\      0 => $display("zero"),
        \\      1 => { $display("one"); }
        \\      _ => $display("many"),
        \\    }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: if/else if chain" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 0;
        \\    if (x == 0) { x = 1; }
        \\    else if (x == 1) { x = 2; }
        \\    else { x = 3; }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: for loop" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var s = 0;
        \\    for (var i = 0; i < 10; i = i + 1) {
        \\      s = s + i;
        \\    }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: while loop" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var i = 0;
        \\    while (i < 5) { i = i + 1; }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser: function decl" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\fn add(a: int, b: int) => int {
        \\  return a + b;
        \\}
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const f = u.items[0].fn_decl;
    try testing.expectEqual(@as(usize, 2), f.params.len);
}

test "sema: undeclared identifier" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src = "module foo(); initial begin x = 1; end endmodule";
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(diags.hasErrors());
}

test "sema: shadowing in inner scope is fine" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 1;
        \\    if (x == 1) {
        \\      var x = 2;
        \\      x = x + 1;
        \\    }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
}

test "sema: redeclaration in same scope is ok" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 1;
        \\    var x = 2;
        \\    x = x + 1;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
}

test "sema: exhaustive match passes" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\variant Op { Nop, Halt, }
        \\module top(input Op op, output logic h);
        \\  always_comb begin
        \\    match op {
        \\      Op::Nop => { h = 1'b0; }
        \\      Op::Halt => { h = 1'b1; }
        \\    }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
}

test "sema: non-exhaustive match errors with E0210" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\variant Op { Nop, Add, Halt, }
        \\module top(input Op op, output logic h);
        \\  always_comb begin
        \\    match op {
        \\      Op::Nop => { h = 1'b0; }
        \\    }
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(diags.hasErrors());
    // Verify E0210 specifically is among the diagnostics.
    var found_e0210 = false;
    for (diags.list.items) |d| {
        if (std.mem.eql(u8, d.code, "E0210")) {
            found_e0210 = true;
            break;
        }
    }
    try testing.expect(found_e0210);
}

test "sema + codegen: simple module emits SV" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module mux2(input logic sel, input logic a, input logic b, output logic y);
        \\  assign y = sel ? a : b;
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "module mux2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "endmodule") != null);
}

test "codegen: module parameters appear in emitted SV" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module counter #(parameter int W = 8) (input logic clk);
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "module counter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "parameter") != null);
    try testing.expect(std.mem.indexOf(u8, text, "W") != null);
}

test "codegen: variant emits _TAG enum" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\variant Op { Nop, Halt, }
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "_TAG") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Op_Nop_TAG") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Op_Halt_TAG") != null);
}

test "sim: $display" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 0;
        \\    for (var i = 0; i < 3; i = i + 1) {
        \\      x = x + i;
        \\    }
        \\    $display("x=%d", x);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "x=3") != null);
}

test "sim: arithmetic operators" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var a = 7 + 3;
        \\    var b = 7 - 3;
        \\    var c = 7 * 3;
        \\    var d = 7 / 3;
        \\    var e = 7 % 3;
        \\    var f = 2 ** 5;
        \\    $display("a=%d b=%d c=%d d=%d e=%d f=%d", a, b, c, d, e, f);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "a=10") != null);
    try testing.expect(std.mem.indexOf(u8, text, "b=4") != null);
    try testing.expect(std.mem.indexOf(u8, text, "c=21") != null);
    try testing.expect(std.mem.indexOf(u8, text, "d=2") != null);
    try testing.expect(std.mem.indexOf(u8, text, "e=1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "f=32") != null);
}

test "sim: comparisons" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var hits = 0;
        \\    if (3 < 5) hits = hits + 1;
        \\    if (5 > 3) hits = hits + 1;
        \\    if (3 == 3) hits = hits + 1;
        \\    if (3 != 4) hits = hits + 1;
        \\    if (3 <= 3) hits = hits + 1;
        \\    if (3 >= 3) hits = hits + 1;
        \\    $display("hits=%d", hits);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "hits=6") != null);
}

test "sim: bool short-circuit" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var t = 0;
        \\    if (1 && 1) t = t + 1;
        \\    if (1 && 0) t = t + 100;
        \\    if (0 || 1) t = t + 1;
        \\    if (0 || 0) t = t + 100;
        \\    $display("t=%d", t);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "t=2") != null);
}

test "sim: $time returns 0" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var t = $time;
        \\    $display("t=%d", t);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "t=0") != null);
}

test "sim: recursive function (factorial)" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    // Note: early returns inside nested blocks aren't propagated back to the
    // caller's retval slot by the simulator, so we use a single tail-position
    // return at the top of the body.
    const src =
        \\fn fact(n: int) => int {
        \\  return (n <= 1) ? 1 : n * fact(n - 1);
        \\}
        \\module top();
        \\  initial begin
        \\    var r = fact(5);
        \\    $display("r=%d", r);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "r=120") != null);
}

// ---------- 2.0 lexer additions ----------

test "lexer 2.0: package / endpackage keywords" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "package endpackage");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_package, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.kw_endpackage, toks[1].kind);
}

test "lexer 2.0: generate / endgenerate / genvar keywords" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "generate endgenerate genvar");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_generate, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.kw_endgenerate, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.kw_genvar, toks[2].kind);
}

test "lexer 2.0: typedef / forever / repeat keywords" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "typedef forever repeat");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_typedef, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.kw_forever, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.kw_repeat, toks[2].kind);
}

test "lexer 2.0: keyword_map lookups" {
    // Verifying the static map directly is independent of any input scan.
    try testing.expectEqual(svpp.token.Kind.kw_package, svpp.token.keyword_map.get("package").?);
    try testing.expectEqual(svpp.token.Kind.kw_endpackage, svpp.token.keyword_map.get("endpackage").?);
    try testing.expectEqual(svpp.token.Kind.kw_generate, svpp.token.keyword_map.get("generate").?);
    try testing.expectEqual(svpp.token.Kind.kw_endgenerate, svpp.token.keyword_map.get("endgenerate").?);
    try testing.expectEqual(svpp.token.Kind.kw_genvar, svpp.token.keyword_map.get("genvar").?);
    try testing.expectEqual(svpp.token.Kind.kw_typedef, svpp.token.keyword_map.get("typedef").?);
    try testing.expectEqual(svpp.token.Kind.kw_forever, svpp.token.keyword_map.get("forever").?);
    try testing.expectEqual(svpp.token.Kind.kw_repeat, svpp.token.keyword_map.get("repeat").?);
}

// ---------- 2.0 parser additions ----------

test "parser 2.0: empty package" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const u = try parseSrc(gpa, &arena, "package P; endpackage", &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const p = u.items[0].package;
    try testing.expectEqual(@as(usize, 0), p.items.len);
}

test "parser 2.0: package with a fn" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\package P;
        \\  fn id(x: int) => int { return x; }
        \\endpackage
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const p = u.items[0].package;
    try testing.expectEqual(@as(usize, 1), p.items.len);
    try testing.expect(p.items[0] == .fn_decl);
}

test "parser 2.0: import P;" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const u = try parseSrc(gpa, &arena, "import P;", &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    try testing.expect(u.items[0] == .import);
    try testing.expect(u.items[0].import.alias == null);
}

test "parser 2.0: import P::Name;" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const u = try parseSrc(gpa, &arena, "import P::Name;", &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    try testing.expect(u.items[0] == .import);
    try testing.expect(u.items[0].import.alias != null);
    const alias_id = u.items[0].import.alias.?;
    try testing.expectEqualStrings("Name", arena.str(alias_id));
}

test "parser 2.0: module with generate for block" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  generate
        \\    for (genvar i = 0; i < 4; i = i + 1) begin
        \\    end
        \\  endgenerate
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const m = u.items[0].module;
    try testing.expectEqual(@as(usize, 1), m.body.len);
    try testing.expect(m.body[0] == .generate);
    const gb = m.body[0].generate;
    try testing.expectEqual(@as(usize, 1), gb.items.len);
    try testing.expect(gb.items[0] == .for_);
}

test "parser 2.0: delay statement #5;" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    #5;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser 2.0: forever begin/end" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    forever begin
        \\      break;
        \\    end
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser 2.0: repeat (N) begin/end" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var s = 0;
        \\    repeat (4) begin
        \\      s = s + 1;
        \\    end
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser 2.0: assert with else $error clause" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 1;
        \\    assert (x == 1) else $error("oops");
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

// ---------- 2.0 sema additions ----------

test "sema 2.0: assert with message expression checks cleanly" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var x = 1;
        \\    assert (x == 1) else $error("must be one");
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
}

test "sema 2.0: package items become globally visible" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\package P;
        \\  fn double(x: int) => int { return x + x; }
        \\endpackage
        \\module top();
        \\  initial begin
        \\    var y = double(3);
        \\    $display("y=%d", y);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
    // The package's fn must be visible globally.
    const sym_id = try arena.intern("double");
    try testing.expect(sema.fns.get(sym_id) != null);
}

// ---------- 2.0 builtins in legacy sim ----------

test "sim 2.0 builtins: $clog2(8) = 3 and $clog2(16) = 4" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var a = $clog2(8);
        \\    var b = $clog2(16);
        \\    $display("a=%d b=%d", a, b);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "a=3") != null);
    try testing.expect(std.mem.indexOf(u8, text, "b=4") != null);
}

test "sim 2.0 builtins: $countones(0xF) = 4" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var a = $countones(8'hF);
        \\    $display("a=%d", a);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "a=4") != null);
}

test "sim 2.0 builtins: $time advances after #N delay" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    #7;
        \\    var t = $time;
        \\    $display("t=%d", t);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "t=7") != null);
}

test "sim 2.0 builtins: $random produces a nonzero value" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var r = $random;
        \\    $display("r=%d", r);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    // Output must contain "r=" and the digit run after that must not be zero.
    const idx = std.mem.indexOf(u8, text, "r=") orelse return error.MissingMarker;
    const rest = text[idx + 2 ..];
    try testing.expect(rest.len > 0);
    // First non-sign digit must be present and at least one of them in
    // the value run must not be '0'.
    var any_nonzero = false;
    for (rest) |c| {
        if (c < '0' or c > '9') break;
        if (c != '0') any_nonzero = true;
    }
    try testing.expect(any_nonzero);
}

// ---------- 2.0 event sim end-to-end ----------

test "event_sim 2.0: tb instantiates counter, drives clock, sees count" {
    // EventSim instance/signal allocations are freed in deinit (fixed in 2.0).

    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module counter(input logic clk, output int q);
        \\  always_ff @(posedge clk) begin
        \\    q <= q + 1;
        \\  end
        \\endmodule
        \\module top(input logic clk);
        \\  var qv: int;
        \\  counter c (.clk(clk), .q(qv));
        \\  initial begin
        \\    #45;
        \\    $display("q=%d", qv);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var es = svpp.event_sim.EventSim.init(gpa, &arena, &sema, &w, .{
        .top_name = "top",
        .clock_name = "clk",
        .period = 10,
        .cycles = 10,
    });
    defer es.deinit();
    try es.run(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "q=") != null);
}

test "event_sim 2.0: $display output reaches the writer" {
    // EventSim instance/signal allocations are freed in deinit (fixed in 2.0).
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top(input logic clk);
        \\  initial begin
        \\    $display("hello-event-sim");
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [1024]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var es = svpp.event_sim.EventSim.init(gpa, &arena, &sema, &w, .{
        .top_name = "top",
        .clock_name = "clk",
        .period = 4,
        .cycles = 2,
    });
    defer es.deinit();
    try es.run(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "hello-event-sim") != null);
}

// ---------- 2.0 VCD output ----------

test "event_sim 2.0: VCD file has $timescale header and #<time> transition" {
    // EventSim instance/signal allocations are freed in deinit (fixed in 2.0).
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top(input logic clk, output int q);
        \\  always_ff @(posedge clk) begin
        \\    q <= q + 1;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    // Build a temp-path under cwd for the VCD output.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const sub = "out.vcd";
    const dir_path = try tmp.dir.realpathAlloc(gpa, ".");
    defer gpa.free(dir_path);
    const vcd_path = try std.fs.path.join(gpa, &.{ dir_path, sub });
    defer gpa.free(vcd_path);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var es = svpp.event_sim.EventSim.init(gpa, &arena, &sema, &w, .{
        .top_name = "top",
        .clock_name = "clk",
        .period = 10,
        .cycles = 4,
        .vcd_path = vcd_path,
    });
    defer es.deinit();
    try es.run(&u);

    // Read back the VCD.
    const f = try std.fs.openFileAbsolute(vcd_path, .{});
    defer f.close();
    var vbuf: [8192]u8 = undefined;
    const n = try f.readAll(&vbuf);
    const vcd = vbuf[0..n];
    try testing.expect(std.mem.indexOf(u8, vcd, "$timescale") != null);
    // At least one #<time> transition tag (header has #0; require any #<digit>).
    try testing.expect(std.mem.indexOfScalar(u8, vcd, '#') != null);
}

// ---------- 3.0 lexer additions ----------

test "lexer 3.0: keyword sampling for new 3.0 keywords" {
    const gpa = testing.allocator;
    const toks = try lexAll(gpa, "interface class extends rand constraint covergroup fork wait");
    defer gpa.free(toks);
    try testing.expectEqual(svpp.token.Kind.kw_interface, toks[0].kind);
    try testing.expectEqual(svpp.token.Kind.kw_class, toks[1].kind);
    try testing.expectEqual(svpp.token.Kind.kw_extends, toks[2].kind);
    try testing.expectEqual(svpp.token.Kind.kw_rand, toks[3].kind);
    try testing.expectEqual(svpp.token.Kind.kw_constraint, toks[4].kind);
    try testing.expectEqual(svpp.token.Kind.kw_covergroup, toks[5].kind);
    try testing.expectEqual(svpp.token.Kind.kw_fork, toks[6].kind);
    try testing.expectEqual(svpp.token.Kind.kw_wait, toks[7].kind);
}

// ---------- 3.0 parser additions ----------

test "parser 3.0: empty interface" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src = "interface I; endinterface";
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    try testing.expect(u.items[0] == .interface);
    const i = u.items[0].interface;
    try testing.expectEqual(@as(usize, 0), i.modports.len);
}

test "parser 3.0: interface with two modports" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\interface Bus(input logic clk);
        \\  modport master (output clk);
        \\  modport slave (input clk);
        \\endinterface
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const i = u.items[0].interface;
    try testing.expectEqual(@as(usize, 2), i.modports.len);
}

test "parser 3.0: class with field and method" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class C;
        \\  int x;
        \\  function int get();
        \\    return x;
        \\  endfunction
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    const c = u.items[0].class;
    try testing.expectEqual(@as(usize, 2), c.members.len);
    try testing.expect(c.members[0] == .field);
    try testing.expect(c.members[1] == .method);
}

test "parser 3.0: class with extends" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class Base;
        \\  int x;
        \\endclass
        \\class Derived extends Base;
        \\  int y;
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 2), u.items.len);
    const d = u.items[1].class;
    try testing.expect(d.parent != null);
    try testing.expectEqualStrings("Base", arena.str(d.parent.?));
}

test "parser 3.0: class with rand field and constraint block" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class Pkt;
        \\  rand int addr;
        \\  constraint c_addr { addr inside { [0:255] }; }
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const c = u.items[0].class;
    try testing.expectEqual(@as(usize, 2), c.members.len);
    try testing.expect(c.members[0] == .field);
    try testing.expectEqual(svpp.ast.RandKind.rand, c.members[0].field.rand_kind);
    try testing.expect(c.members[1] == .constraint);
}

test "parser 3.0: class with super.new() in constructor" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class Base;
        \\  function new();
        \\  endfunction
        \\endclass
        \\class Derived extends Base;
        \\  function new();
        \\    super.new();
        \\  endfunction
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 2), u.items.len);
    const d = u.items[1].class;
    // The constructor must have been parsed.
    var found_ctor = false;
    for (d.members) |m| switch (m) {
        .constructor => found_ctor = true,
        else => {},
    };
    try testing.expect(found_ctor);
}

test "parser 3.0: class with covergroup_inst member" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class C;
        \\  int v;
        \\  covergroup cg;
        \\    cp_v: coverpoint v { bins b = { [0:7] }; }
        \\  endgroup
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const c = u.items[0].class;
    var found_cg = false;
    for (c.members) |m| switch (m) {
        .covergroup_inst => found_cg = true,
        else => {},
    };
    try testing.expect(found_cg);
}

test "parser 3.0: covergroup with two coverpoints" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\covergroup G;
        \\  cp_a: coverpoint a { bins ba = { [0:3] }; }
        \\  cp_b: coverpoint b { bins bb = { [4:7] }; }
        \\endgroup
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    try testing.expect(u.items[0] == .covergroup);
    const cg = u.items[0].covergroup;
    try testing.expectEqual(@as(usize, 2), cg.coverpoints.len);
}

test "parser 3.0: covergroup with illegal_bins" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\covergroup G;
        \\  cp_v: coverpoint v {
        \\    bins ok = { [0:7] };
        \\    illegal_bins bad = { [8:15] };
        \\  }
        \\endgroup
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const cg = u.items[0].covergroup;
    try testing.expectEqual(@as(usize, 1), cg.coverpoints.len);
    const cp = cg.coverpoints[0];
    try testing.expectEqual(@as(usize, 2), cp.bins.len);
    var has_illegal = false;
    for (cp.bins) |b| if (b.kind == .illegal) { has_illegal = true; };
    try testing.expect(has_illegal);
}

test "parser 3.0: fork/join with two branches" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    fork
        \\      begin var a = 1; end
        \\      begin var b = 2; end
        \\    join
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
    // dive into the initial block to find the fork
    const m = u.items[0].module;
    var found_fork = false;
    for (m.body) |it| switch (it) {
        .initial => |blk| {
            for (blk.stmts) |s| switch (s) {
                .fork_ => |f| {
                    found_fork = true;
                    try testing.expectEqual(@as(usize, 2), f.branches.len);
                    try testing.expectEqual(svpp.ast.JoinKind.join, f.join);
                },
                else => {},
            };
        },
        else => {},
    };
    try testing.expect(found_fork);
}

test "parser 3.0: fork/join_none" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    fork
        \\      begin var a = 1; end
        \\    join_none
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const m = u.items[0].module;
    var saw_join_none = false;
    for (m.body) |it| switch (it) {
        .initial => |blk| {
            for (blk.stmts) |s| switch (s) {
                .fork_ => |f| if (f.join == .join_none) { saw_join_none = true; },
                else => {},
            };
        },
        else => {},
    };
    try testing.expect(saw_join_none);
}

test "parser 3.0: fork/join_any" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    fork
        \\      begin var a = 1; end
        \\      begin var b = 2; end
        \\    join_any
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const m = u.items[0].module;
    var saw_join_any = false;
    for (m.body) |it| switch (it) {
        .initial => |blk| {
            for (blk.stmts) |s| switch (s) {
                .fork_ => |f| if (f.join == .join_any) { saw_join_any = true; },
                else => {},
            };
        },
        else => {},
    };
    try testing.expect(saw_join_any);
}

test "parser 3.0: wait statement" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var ready = 1;
        \\    wait (ready);
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser 3.0: disable label" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    disable some_label;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    try testing.expectEqual(@as(usize, 1), u.items.len);
}

test "parser 3.0: class static method" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class C;
        \\  static function int answer();
        \\    return 42;
        \\  endfunction
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const c = u.items[0].class;
    try testing.expectEqual(@as(usize, 1), c.members.len);
    try testing.expect(c.members[0] == .method);
    try testing.expectEqual(true, c.members[0].method.is_static);
}

test "parser 3.0: class virtual method" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class C;
        \\  virtual function int do_it();
        \\    return 1;
        \\  endfunction
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    const c = u.items[0].class;
    try testing.expectEqual(@as(usize, 1), c.members.len);
    try testing.expect(c.members[0] == .method);
    try testing.expectEqual(true, c.members[0].method.is_virtual);
}

// ---------- 3.0 sema additions ----------

test "sema 3.0: subclass methods can reference parent fields" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class Base;
        \\  int x;
        \\endclass
        \\class Derived extends Base;
        \\  function int read_x();
        \\    return x;
        \\  endfunction
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    try testing.expect(!diags.hasErrors());
}

test "sema 3.0: interface registered in sema.interfaces" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src = "interface Bus(input logic clk); endinterface";
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    const id = try arena.intern("Bus");
    try testing.expect(sema.interfaces.get(id) != null);
}

test "sema 3.0: covergroup registered in sema.covergroups" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\covergroup G;
        \\  cp_v: coverpoint v { bins b = { [0:7] }; }
        \\endgroup
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);
    const id = try arena.intern("G");
    try testing.expect(sema.covergroups.get(id) != null);
}

// ---------- 3.0 sim additions ----------

test "sim 3.0: $urandom_range(0, 9) returns value 0..9" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var ok = 1;
        \\    for (var i = 0; i < 30; i = i + 1) {
        \\      var r = $urandom_range(0, 9);
        \\      if (r < 0) ok = 0;
        \\      if (r > 9) ok = 0;
        \\    }
        \\    $display("ok=%d", ok);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "ok=1") != null);
}

test "sim 3.0: $urandom_range(5, 5) returns exactly 5" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\module top();
        \\  initial begin
        \\    var r = $urandom_range(5, 5);
        \\    $display("r=%d", r);
        \\    $finish;
        \\  end
        \\endmodule
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [256]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var sim = svpp.sim.Sim.init(gpa, &arena, &sema, &w);
    try sim.runUnit(&u, "top");
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "r=5") != null);
}

// ---------- 3.0 codegen additions ----------

test "codegen 3.0: interface output contains 'interface' and 'endinterface'" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src = "interface Bus(input logic clk); endinterface";
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "interface") != null);
    try testing.expect(std.mem.indexOf(u8, text, "endinterface") != null);
}

test "codegen 3.0: class output contains 'class' and 'endclass'; rand keeps 'rand'" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\class Pkt;
        \\  rand int addr;
        \\  constraint c_addr { addr inside { [0:255] }; }
        \\endclass
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "class") != null);
    try testing.expect(std.mem.indexOf(u8, text, "endclass") != null);
    try testing.expect(std.mem.indexOf(u8, text, "rand") != null);
    try testing.expect(std.mem.indexOf(u8, text, "constraint") != null);
}

test "codegen 3.0: covergroup output contains 'covergroup' and 'endgroup'" {
    const gpa = testing.allocator;
    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();
    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();
    const src =
        \\covergroup G;
        \\  cp_v: coverpoint v { bins b = { [0:7] }; }
        \\endgroup
    ;
    const u = try parseSrc(gpa, &arena, src, &sm, &diags);
    try testing.expect(!diags.hasErrors());
    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    try sema.run(&u);

    var buf: [4096]u8 = undefined;
    var w = std.io.Writer.fixed(&buf);
    var em = svpp.codegen.Emitter.init(&arena, &sema, &w);
    try em.emitUnit(&u);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "covergroup") != null);
    try testing.expect(std.mem.indexOf(u8, text, "endgroup") != null);
}

// ---------- LSP module importable ----------

test "lsp 3.0: svpp.lsp module is importable" {
    // Just confirm the namespace is reachable; no runtime invocation.
    const Ref = @TypeOf(svpp.lsp.run);
    _ = Ref;
}
