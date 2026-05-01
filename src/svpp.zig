//! SystemVerilog++ compiler library root.

pub const source = @import("source.zig");
pub const diag = @import("diag.zig");
pub const token = @import("token.zig");
pub const lexer = @import("lexer.zig");
pub const ast = @import("ast.zig");
pub const parser = @import("parser.zig");
pub const types = @import("types.zig");
pub const sema = @import("sema.zig");
pub const codegen = @import("codegen.zig");
pub const sim = @import("sim.zig");
pub const event_sim = @import("event_sim.zig");
pub const lsp = @import("lsp.zig");

pub const version = "3.0.0";
