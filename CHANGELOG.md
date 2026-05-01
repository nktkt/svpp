# Changelog

## 3.0.0 — 2026-04-30

The verification-focused release. svpp grows from a synthesisable transpiler
into a tool that handles SystemVerilog interfaces, classes, randomised
stimulus, functional coverage, parallel processes, and ships an LSP server.

### New language features

- **Interfaces** with parameters, ports, and **modports** —
  `interface bus_if (input logic clk); logic data; modport master(output data); endinterface`
- Modules can take **interface ports** (`module m (bus_if.master bus);`).
- **Classes** with single inheritance, methods (`function`/`task`),
  constructors (`new`), and access modifiers (`local`, `protected`, `static`,
  `virtual`).
- **`super`**, **`this`**, **`null`**, **`new`** as expressions and as
  field names after `.`.
- **`rand`** / **`randc`** field modifiers.
- **`constraint Name { … }`** blocks containing arbitrary boolean
  expressions, `inside { … }` membership constraints, and
  `if (cond) { … }` implications.
- **`covergroup G; <name>: coverpoint <expr> { bins B = {[lo:hi]}; … } endgroup`**
  with `bins` / `illegal_bins` / `ignore_bins`.
- **`fork ... join`**, **`fork ... join_none`**, **`fork ... join_any`**.
- **`wait (expr);`** and **`disable label;`** statements.
- **`function`** / **`endfunction`** and **`task`** / **`endtask`** keywords
  for class methods.
- **`$urandom_range(lo, hi)`** built-in returning a value in [lo, hi].

### Code generation

- Native SystemVerilog output for interfaces, modports, classes (with
  `extends`, `local`, `protected`, `static`, `virtual`, `rand`, `randc`),
  constraint blocks (with `inside`, `if`), covergroups (with all bin kinds),
  and fork/join blocks.
- `super`, `this`, `new` correctly emitted in dot-expressions.

### LSP server

`svpp lsp` runs the language-server protocol over stdin/stdout.

- **initialize** / **initialized** / **shutdown** / **exit**
- **textDocument/didOpen** / **didChange** (full sync) / **didSave**
- **textDocument/publishDiagnostics** — every parse / sema diagnostic
  is reported with proper `range`, `severity`, `code`, and `message`.

Test it with any LSP client; `svpp-lsp` reports `serverInfo.version = 3.0.0`.

### Built-in `$urandom_range`

Both the legacy 1.0 simulator and the 2.0 hierarchical simulator now
implement `$urandom_range(hi)` and `$urandom_range(lo, hi)` using the same
splitmix-style PRNG.

### Format-string improvements

`$display` / `$write` / `$monitor` now accept SystemVerilog width
specifiers like `%0d`, `%4h`, `%8b`. The leading digit run is consumed and
ignored (we always use the natural width).

### Examples (21 total, up from 16)

- `iface_demo.svpp` — interface with master/slave modports
- `class_demo.svpp` — class hierarchy with `rand`, `constraint`, `super.new()`
- `uart.svpp`       — UART transmitter using a SystemVerilog interface
- `randomized.svpp` — `$urandom_range` stimulus + functional `covergroup`
- `oop_tb.svpp`     — virtual-method dispatch through `Driver` / `LoopbackDriver`
- `fork_demo.svpp`  — fork/join 3 branches
- `coverage.svpp`   — standalone covergroup attached to a module

### Tests

- 85 tests (up from 59), covering all 3.0 features under the leak-detecting
  allocator.

### Bug fixes from 2.0

- Covergroup label parsing no longer drops the first coverpoint's name
  (was mistakenly using StrId 0 as a sentinel).
- `$display` width specifiers (`%0d`, `%4h`) no longer print literally.

---

## 2.0.0 — 2026-04-30

See `CHANGELOG.md` history for the full 2.0 set: packages, generate blocks,
delays, forever, repeat, assert, multi-module event-driven simulator with VCD.

## 1.0.0 — 2026-04-30

Initial public release. See `CHANGELOG.md` history for the full 1.0 set.
