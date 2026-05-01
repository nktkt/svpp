# svpp — SystemVerilog++

[![version](https://img.shields.io/badge/version-3.0.0-blue)](CHANGELOG.md)
[![zig](https://img.shields.io/badge/zig-0.15.x-orange)](https://ziglang.org)
[![tests](https://img.shields.io/badge/tests-85%2F85-brightgreen)](src/tests.zig)
[![license](https://img.shields.io/badge/license-MIT-green)](LICENSE)

`svpp` is a compiler for **SystemVerilog++**, a dialect that extends a
useful subset of SystemVerilog (IEEE-1800) with modern conveniences. It is
written from scratch in [Zig](https://ziglang.org) (0.15.x) and ships with:

- a front-end (lexer + parser + name-resolver + type-checker),
- a SystemVerilog **code generator** (output is synthesisable SV that
  Vivado, Verilator, Yosys, Quartus, … consume directly),
- two **built-in simulators** — a simple single-process one for testbench
  scripts and a **hierarchical event-driven** one with multi-module
  elaboration, automatic clock generation, and **VCD waveform output**,
- a **Language Server Protocol** daemon for editor integration.

## Highlights

| | |
|--|--|
| **Algebraic data types** | `variant Op { Nop, Add(int), Halt, … }` |
| **Pattern matching** | `match op { Op::Add(x) => …, _ => … }` (exhaustiveness-checked) |
| **Generics** | `generic <int W = 8> module reg_n (…) { … }` (monomorphised) |
| **Optional types** | `T?`, `some(x)`, `none`, `e ?: default`, `e?.field` |
| **Forward pipelines** | `x |> f(a, b)` lowers to `f(x, a, b)` |
| **Modern locals** | `let` / `var` / `const` with optional type annotations |
| **Two body styles** | classic `begin … end` *or* svpp-preferred `{ … }` |
| **Packages** | `package P; … endpackage`, `import P;`, `import P::N;` |
| **Generate blocks** | `generate for (genvar i = 0; i < N; …) begin … end endgenerate` |
| **Concurrency** | `fork … join` / `join_none` / `join_any`, `wait`, `disable` |
| **Verification** | `class`, single inheritance, `virtual`, `rand`/`randc`, `constraint`, `covergroup`/`coverpoint`/`bins` |
| **Interfaces** | `interface I; … modport master(…); endinterface` plus interface-typed module ports |
| **Assertions** | `assert (cond) else $error("…", a, b);` (also `$warning`/`$info`/`$fatal`) |
| **Built-ins** | `$clog2`, `$bits`, `$signed`, `$unsigned`, `$countones`, `$random`, `$urandom`, `$urandom_range`, `$time`, `$display`, `$monitor`, `$strobe`, `$dumpfile`, `$dumpvars`, … |

## Quick start

Requires **Zig 0.15.x**.

```sh
git clone https://github.com/<you>/svpp.git
cd svpp
zig build              # produces ./zig-out/bin/svpp
zig build test         # 85 tests, all passing
```

Try the examples:

```sh
# Run a simple testbench in the legacy single-process simulator
./zig-out/bin/svpp sim examples/match_demo.svpp

# Translate to plain SystemVerilog
./zig-out/bin/svpp emit-sv examples/alu.svpp

# Hierarchical event-driven simulation with auto-generated clock and VCD
./zig-out/bin/svpp sim examples/tb_clocked.svpp \
    --top tb --clock clk --period 10 --cycles 16 --vcd /tmp/wave.vcd
```

## CLI

| Command            | What it does                                                |
| ------------------ | ----------------------------------------------------------- |
| `svpp build F`     | Lex → parse → type-check → write `<stem>.sv` to disk        |
| `svpp check F`     | Front-end only; report diagnostics                          |
| `svpp emit-sv F`   | Print emitted SystemVerilog to stdout                       |
| `svpp sim F …`     | Run the simulator. With `--clock`/`--cycles`/`--vcd` the hierarchical engine is used. |
| `svpp fmt F`       | Format the source                                           |
| `svpp lsp`         | Run the Language Server Protocol daemon (stdin/stdout)      |
| `svpp version`     | Print version                                               |
| `svpp help`        | Print help                                                  |

`sim` flags: `--top NAME`, `--clock SIGNAL`, `--period N`, `--cycles N`, `--vcd PATH`.

## A taste of the language

```svpp
variant Op {
    Nop,
    Add,
    Sub,
    Halt,
}

module alu(
    input  logic [7:0] a,
    input  logic [7:0] b,
    input  Op          op,
    output logic [7:0] r,
    output logic       halt
);
    always_comb begin
        match op {
            Op::Nop  => { r = 8'd0;  halt = 1'b0; }
            Op::Add  => { r = a + b; halt = 1'b0; }
            Op::Sub  => { r = a - b; halt = 1'b0; }
            Op::Halt => { r = 8'hFF; halt = 1'b1; }
        }
    end
endmodule
```

`svpp emit-sv` lowers this to plain SystemVerilog: an `Op_tag_t` enum, an
`Op_t` packed-struct union, and a `case (op.tag)` switch with one arm per
variant — all synthesisable.

See [`docs/LANGUAGE.md`](docs/LANGUAGE.md) for the full language
specification, and [`examples/`](examples) for 23 working programs covering
counters, FIFOs, FSMs, ALUs, packaged designs, generate blocks, pipelines,
clock-driven testbenches, randomised stimulus, functional coverage, OOP
testbenches, interfaces with modports, fork/join concurrency, and more.

## Architecture

```
src/
  source.zig    — file/span/loc tracking
  diag.zig      — diagnostic engine with caret rendering
  token.zig     — token kinds + keyword table
  lexer.zig     — tokenizer
  ast.zig       — AST node types + interning arena
  parser.zig    — recursive-descent parser
  types.zig     — type system
  sema.zig      — name resolution, type checking, elaboration
  codegen.zig   — SystemVerilog emitter
  sim.zig       — 1.0 single-process simulator (initial blocks)
  event_sim.zig — 2.0 hierarchical event-driven simulator + VCD writer
  lsp.zig       — 3.0 Language Server Protocol daemon
  main.zig      — CLI driver
  tests.zig     — test suite (85 tests)
```

Roughly 10 500 lines of Zig in total.

## Project status

This project is a from-scratch implementation built up in three releases:

- **1.0** — front-end, codegen, single-process simulator, 11 examples, 37 tests
- **2.0** — packages, generate, hierarchical event-driven simulator, VCD, 16 examples, 59 tests
- **3.0** — interfaces, classes, `rand`/`constraint`, `covergroup`, `fork`/`join`, LSP, 23 examples, 85 tests

See [`CHANGELOG.md`](CHANGELOG.md) for the full release history.

## Contributing

Issues and pull requests are welcome. Before submitting, please run
`zig build test` and make sure all 85 tests pass.

## License

[MIT](LICENSE).
