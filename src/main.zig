//! svpp CLI driver.
const std = @import("std");
const svpp = @import("svpp");

const usage =
    \\svpp 3.0.0 - SystemVerilog++ compiler
    \\
    \\Usage:
    \\  svpp <command> <file.svpp> [options]
    \\
    \\Commands:
    \\  build <file>           Lex, parse, type-check, emit SystemVerilog → <stem>.sv
    \\  check <file>           Front-end only; report diagnostics
    \\  fmt   <file>           Format the source
    \\  emit-sv <file>         Print emitted SystemVerilog to stdout
    \\  sim   <file> [--top T] [--clock S] [--period P] [--cycles N] [--vcd PATH]
    \\                         Run the built-in simulator. With --clock or --cycles
    \\                         the 2.0 hierarchical event-driven engine is used.
    \\  lsp                    Run the LSP server (stdin/stdout JSON-RPC)
    \\  version                Print version
    \\  help                   Print this help
    \\
;

pub fn main() !void {
    var arena_inst = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_inst.deinit();
    const gpa = std.heap.smp_allocator;

    var stdout_buf: [4096]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdout_w = std.fs.File.stdout().writer(&stdout_buf);
    var stderr_w = std.fs.File.stderr().writer(&stderr_buf);
    const out = &stdout_w.interface;
    const err = &stderr_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    var args_iter = try std.process.argsWithAllocator(arena_inst.allocator());
    defer args_iter.deinit();
    _ = args_iter.next();

    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(arena_inst.allocator());
    while (args_iter.next()) |a| {
        const dup = try arena_inst.allocator().dupe(u8, a);
        try args_list.append(arena_inst.allocator(), dup);
    }
    const args = args_list.items;

    if (args.len == 0 or std.mem.eql(u8, args[0], "help") or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        try out.writeAll(usage);
        return;
    }
    if (std.mem.eql(u8, args[0], "version") or std.mem.eql(u8, args[0], "--version")) {
        try out.print("svpp {s}\n", .{svpp.version});
        return;
    }
    if (std.mem.eql(u8, args[0], "lsp")) {
        try svpp.lsp.run(gpa);
        return;
    }

    const cmd = args[0];

    if (args.len < 2) {
        try err.writeAll("svpp: missing input file\n");
        try err.writeAll(usage);
        return;
    }
    const file_path = args[1];

    var sm = svpp.source.SourceManager.init(gpa);
    defer sm.deinit();
    const file_id = sm.loadFile(file_path) catch |e| {
        try err.print("svpp: cannot read '{s}': {s}\n", .{ file_path, @errorName(e) });
        return;
    };
    const file = sm.get(file_id);

    var diags = svpp.diag.Engine.init(gpa, &sm);
    defer diags.deinit();

    if (std.mem.eql(u8, cmd, "fmt")) {
        // Trivial pass-through formatter for v1.0
        try out.writeAll(file.text);
        return;
    }

    const tokens = try svpp.lexer.tokenize(gpa, file_id, file.text, &diags);
    defer gpa.free(tokens);

    var arena = svpp.ast.Arena.init(gpa);
    defer arena.deinit();

    const unit = svpp.parser.parse(&arena, file_id, file.text, tokens, &diags) catch |e| {
        try err.print("svpp: parse failed: {s}\n", .{@errorName(e)});
        try diags.render(err);
        return;
    };

    var sema = svpp.sema.Sema.init(gpa, &arena, &diags);
    defer sema.deinit();
    sema.run(&unit) catch |e| {
        try err.print("svpp: sema failed: {s}\n", .{@errorName(e)});
        try diags.render(err);
        return;
    };

    try diags.render(err);

    if (diags.hasErrors() and !std.mem.eql(u8, cmd, "check")) {
        try err.writeAll("svpp: errors prevent further processing\n");
        return;
    }

    if (std.mem.eql(u8, cmd, "check")) {
        if (!diags.hasErrors()) try out.writeAll("ok\n");
        return;
    }

    if (std.mem.eql(u8, cmd, "emit-sv")) {
        var em = svpp.codegen.Emitter.init(&arena, &sema, out);
        try em.emitUnit(&unit);
        return;
    }

    if (std.mem.eql(u8, cmd, "build")) {
        const stem = stemOf(file_path);
        const out_path = try std.fmt.allocPrint(arena_inst.allocator(), "{s}.sv", .{stem});
        const f = try std.fs.cwd().createFile(out_path, .{ .truncate = true });
        defer f.close();
        var fbuf: [8192]u8 = undefined;
        var fw = f.writer(&fbuf);
        var em = svpp.codegen.Emitter.init(&arena, &sema, &fw.interface);
        try em.emitUnit(&unit);
        try fw.interface.flush();
        try out.print("svpp: wrote {s}\n", .{out_path});
        return;
    }

    if (std.mem.eql(u8, cmd, "sim")) {
        var top: []const u8 = "top";
        var clock: ?[]const u8 = null;
        var period: u64 = 10;
        var cycles: u64 = 100;
        var vcd: ?[]const u8 = null;
        var event_mode: bool = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--top") and i + 1 < args.len) {
                top = args[i + 1];
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--clock") and i + 1 < args.len) {
                clock = args[i + 1];
                event_mode = true;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--period") and i + 1 < args.len) {
                period = std.fmt.parseInt(u64, args[i + 1], 10) catch 10;
                event_mode = true;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--cycles") and i + 1 < args.len) {
                cycles = std.fmt.parseInt(u64, args[i + 1], 10) catch 100;
                event_mode = true;
                i += 1;
            } else if (std.mem.eql(u8, args[i], "--vcd") and i + 1 < args.len) {
                vcd = args[i + 1];
                event_mode = true;
                i += 1;
            }
        }
        if (event_mode) {
            var es = svpp.event_sim.EventSim.init(gpa, &arena, &sema, out, .{
                .top_name = top,
                .clock_name = clock,
                .period = period,
                .cycles = cycles,
                .vcd_path = vcd,
            });
            defer es.deinit();
            try es.run(&unit);
            return;
        }
        var sim = svpp.sim.Sim.init(gpa, &arena, &sema, out);
        try sim.runUnit(&unit, top);
        return;
    }

    try err.print("svpp: unknown command '{s}'\n", .{cmd});
    try err.writeAll(usage);
}

fn stemOf(path: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse path.len;
    const sep = std.mem.lastIndexOfScalar(u8, path, '/') orelse 0;
    return path[if (sep == 0) 0 else sep + 1 .. dot];
}
