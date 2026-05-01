# SystemVerilog++ — Language Specification (v1.0)

SystemVerilog++ (svpp) is a strict superset of a useful subset of SystemVerilog (IEEE-1800), adding modern language features that compile down to plain SystemVerilog so the result still synthesises and simulates with existing tooling.

The reference implementation is the `svpp` compiler written in Zig (this repository).

---

## 1. Lexical structure

### 1.1 Comments
```
// line comment
/* block comment, /* may nest */ */
```

### 1.2 Identifiers
`[A-Za-z_][A-Za-z0-9_$]*`. Escaped identifiers (`\foo bar `) are accepted but discouraged.

### 1.3 Literals

| Form              | Example          | Meaning                 |
| ----------------- | ---------------- | ----------------------- |
| Decimal           | `42`             | Unsized integer         |
| Sized binary      | `8'b1010_1010`   | 8-bit binary literal    |
| Sized hex         | `16'hDEAD`       | 16-bit hex literal      |
| Sized octal       | `6'o17`          | 6-bit octal literal     |
| Sized decimal     | `12'd123`        | 12-bit decimal literal  |
| Real              | `3.14`, `1e9`    | real number             |
| String            | `"hello\n"`      | string                  |
| Char              | `'a'`            | 8-bit ASCII             |
| `'0`, `'1`, `'x`, `'z` | unsized fill     | replicates bit          |

Underscores are permitted inside numeric literals for readability.

### 1.4 Keywords (additions over SV)
```
module endmodule  input output inout  logic bit reg wire
parameter localparam  always always_ff always_comb always_latch
posedge negedge  if else case endcase  for while do  begin end
assign  initial  return break continue
// svpp additions:
fn let var const  enum struct union variant  match
generic where  trait impl  pub  import as
optional some none  coroutine yield await  pipeline stage
assert assume cover property sequence
```

### 1.5 Operators (additions over SV)
```
== != <= >= < >  + - * / % **  & | ^ ~ << >> <<< >>>
&& || !  ?:  =  <= (non-blocking)
// svpp additions:
?.        // optional chaining
?:        // null-coalescing (when LHS is optional)
|>        // pipeline / forward composition
==>       // implication (in assertions)
=>        // match arm
::         // path separator (Module::name)
```

---

## 2. Types

### 2.1 Built-in scalar types
- `bit`     — 2-state 1-bit
- `logic`   — 4-state 1-bit
- `byte`    — signed 8-bit
- `int`     — signed 32-bit
- `longint` — signed 64-bit
- `uint`    — unsigned 32-bit (svpp)
- `real`    — IEEE-754 64-bit
- `bool`    — 2-state boolean (svpp; lowers to `bit`)
- `string`  — dynamic string (simulation only)

### 2.2 Vectors and arrays
```
logic [7:0]      byte_bus;     // 8-bit packed
logic [7:0][3:0] matrix;       // 8 x 4 packed
int  arr [0:15];               // unpacked array
int  dyn [];                   // dynamic array (sim)
```

### 2.3 Structs
```
struct packed {
    logic [7:0] op;
    logic [3:0] rd;
    logic [3:0] rs;
} Instr;
```

### 2.4 Enums
```
enum logic [1:0] { IDLE, FETCH, EXEC, COMMIT } State;
```

### 2.5 Algebraic data types (svpp)
```
variant Op {
    Nop,
    Add(logic [7:0] a, logic [7:0] b),
    Load { addr: logic [15:0], width: logic [1:0] },
    Halt,
}
```
Lowered to a `(tag, payload)` packed struct. Pattern matching is exhaustive.

### 2.6 Optional types (svpp)
`optional<T>` or shorthand `T?`. Constructors: `some(x)`, `none`. Access via `?.` or `match`.

### 2.7 Generics (svpp)
```
generic <int W = 8>
module reg_n (
    input  logic clk,
    input  logic [W-1:0] d,
    output logic [W-1:0] q
);
    always_ff @(posedge clk) q <= d;
endmodule
```
Generics are monomorphised at elaboration time. Each distinct instantiation produces a uniquely-named SystemVerilog module.

### 2.8 Traits (svpp)
```
trait Reducible<T> { fn reduce(a: T, b: T) -> T; }
impl Reducible<int> for AddOp { fn reduce(a, b) -> int { return a + b; } }
```
Used for parameterising generic modules over operations.

---

## 3. Modules

```
module name #(parameter list) (port list);
    // declarations and behaviour
endmodule
```

Ports keep SV semantics (`input`/`output`/`inout`). svpp also allows:

```
pub module Counter #(W: int = 8) (
    in  clk: logic,
    in  rst: logic,
    out q:   logic[W],
) {
    var count: logic[W] = 0;
    always_ff (posedge clk) {
        count <= rst ? 0 : count + 1;
    }
    assign q = count;
}
```

Both syntaxes are accepted; the `{ }` form is the svpp-preferred style.

---

## 4. Expressions

Standard precedence as SystemVerilog, plus:

- `e ?. field`     — yields `optional<typeof(field)>`
- `e1 ?: e2`       — if `e1` is `some(x)`, use `x`, else `e2`
- `e |> f(args)`   — equivalent to `f(e, args)`
- `match e { pat => expr, ... }` — expression form

### 4.1 Pattern matching
```
match opcode {
    Nop                 => skip,
    Add(a, b)           => result = a + b,
    Load{addr, width:_} => result = mem[addr],
    Halt                => done = 1,
}
```
The compiler proves exhaustiveness; missing arms are a compile error.

---

## 5. Statements

`begin/end` blocks and `{ }` blocks are interchangeable. svpp introduces `let`/`var`:

```
let x: int = 3;     // immutable in this scope
var y: int = 0;     // mutable
y = y + x;
```

`always_ff (posedge clk)` is sugar for `always_ff @(posedge clk)`.

---

## 6. Coroutines (svpp)

```
coroutine driver(bus: virtual Bus) {
    while (true) {
        await bus.ready;
        bus.data <= next();
        yield;
    }
}
```
Coroutines are simulation-only constructs that lower to SV `task`s with state machines.

---

## 7. Pipelines (svpp)

```
pipeline alu_pipe stages 3 (in op: Op, in a: int, in b: int, out r: int) {
    stage 0 { let s = decode(op); }
    stage 1 { let t = compute(s, a, b); }
    stage 2 { r = t; }
}
```
Lowers to a multi-stage register chain with valid/ready handshake.

---

## 8. Compilation

`svpp build foo.svpp` produces:
- `foo.sv`     — emitted SystemVerilog (synthesisable subset)
- `foo.svh`    — package of types/parameters

`svpp sim foo.svpp` runs the built-in event-driven simulator on `module top`.

`svpp check foo.svpp` runs the front-end only and reports diagnostics.

`svpp fmt foo.svpp` formats the source.

`svpp emit-sv foo.svpp` prints the SV translation to stdout.

---

## 9. Diagnostics

All diagnostics carry a span (`file:line:col`), severity, code (`Exxxx`), and a human message with caret-pointed source excerpt.

---

## 10. Conformance

A program is well-formed if it lexes, parses, type-checks, elaborates, and exhaustiveness-checks without error. The emitted SystemVerilog is required to be synthesisable for the synthesisable subset (no coroutines, no dynamic arrays in synthesisable code).

---

This document is normative for v1.0.
