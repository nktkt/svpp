//! Event-driven, hierarchical simulator for SystemVerilog++ (2.0).
//!
//! Compared to sim.zig (the 1.0 single-process simulator), this engine:
//!   * Elaborates the top module's instance tree.
//!   * Maintains a flat signal table indexed by hierarchical path.
//!   * Drives one or more clocks deterministically.
//!   * Runs always_ff blocks on the appropriate clock edge.
//!   * Re-evaluates always_comb blocks to a fixed point after any write.
//!   * Sequences `initial` blocks across `#N` delays.
//!   * Emits VCD waveforms.
//!
//! The model is cycle-stepped: the user supplies `--cycles N` and `--period P`.
//! The single named clock toggles every `P/2` time units.
const std = @import("std");
const ast = @import("ast.zig");
const sema_mod = @import("sema.zig");
const sim_mod = @import("sim.zig");

pub const Value = sim_mod.Value;

pub const Options = struct {
    top_name: []const u8 = "top",
    clock_name: ?[]const u8 = null,
    period: u64 = 10,
    cycles: u64 = 100,
    vcd_path: ?[]const u8 = null,
};

const SignalId = u32;

const Signal = struct {
    name: []const u8, // hierarchical
    short: []const u8, // last segment
    value: Value,
    last_value: Value,
    vcd_last: Value,
    width: u32,
    vcd_id: []const u8,
};

const ProcessKind = enum { initial, always_ff, always_comb };

const Process = struct {
    kind: ProcessKind,
    instance_idx: u32,
    block: *ast.Block, // body
    sensitivity: []const ast.SensitivityItem,
    // Runtime state for initial-block resumption:
    pc: u32 = 0, // index of the next statement at the top level
    waiting_until: u64 = 0,
    done: bool = false,
    pending_body: ?*ast.Stmt = null,
};

const Instance = struct {
    name: []const u8,
    module: *ast.Module,
    parent: ?u32,
    /// Map from in-module identifier StrId → flat SignalId
    sig_map: std.AutoHashMapUnmanaged(ast.StrId, SignalId) = .{},
};

pub const EventSim = struct {
    gpa: std.mem.Allocator,
    arena: *ast.Arena,
    sema: *sema_mod.Sema,
    out: *std.io.Writer,
    opts: Options,

    instances: std.ArrayListUnmanaged(Instance) = .empty,
    signals: std.ArrayListUnmanaged(Signal) = .empty,
    processes: std.ArrayListUnmanaged(Process) = .empty,

    sim_time: u64 = 0,
    finished: bool = false,
    rand_state: u64 = 0xdeadbeef,
    vcd_writer: ?std.fs.File = null,
    vcd_buf: std.ArrayListUnmanaged(u8) = .empty,

    /// Clock signal id, if any.
    clk_sig: ?SignalId = null,
    port_links: std.ArrayListUnmanaged(PortLink) = .empty,

    pub const PortLink = struct {
        sub_sig: SignalId,
        caller_inst: u32,
        caller_expr: *ast.Expr,
        dir: ast.PortDir,
    };

    pub fn init(gpa: std.mem.Allocator, arena: *ast.Arena, sema: *sema_mod.Sema, out: *std.io.Writer, opts: Options) EventSim {
        return .{ .gpa = gpa, .arena = arena, .sema = sema, .out = out, .opts = opts };
    }

    pub fn deinit(self: *EventSim) void {
        for (self.signals.items) |s| {
            self.gpa.free(s.name);
            self.gpa.free(s.vcd_id);
        }
        for (self.instances.items) |*i| {
            self.gpa.free(i.name);
            i.sig_map.deinit(self.gpa);
        }
        self.signals.deinit(self.gpa);
        self.instances.deinit(self.gpa);
        self.processes.deinit(self.gpa);
        self.port_links.deinit(self.gpa);
        self.vcd_buf.deinit(self.gpa);
        if (self.vcd_writer) |f| f.close();
    }

    fn allocSig(self: *EventSim, hier_name: []const u8, short: []const u8, width: u32) !SignalId {
        const id: SignalId = @intCast(self.signals.items.len);
        var vcd_id_buf: [8]u8 = undefined;
        const n = std.fmt.bufPrint(&vcd_id_buf, "s{d}", .{id}) catch "s?";
        const sig: Signal = .{
            .name = try self.gpa.dupe(u8, hier_name),
            .short = short,
            .value = .{ .int = 0 },
            .last_value = .{ .int = 0 },
            .vcd_last = .{ .int = -1 },
            .width = width,
            .vcd_id = try self.gpa.dupe(u8, n),
        };
        try self.signals.append(self.gpa, sig);
        return id;
    }

    fn elaborate(self: *EventSim, top: *ast.Module, parent_path: []const u8, parent_idx: ?u32) anyerror!u32 {
        const inst_idx: u32 = @intCast(self.instances.items.len);
        try self.instances.append(self.gpa, .{
            .name = try self.gpa.dupe(u8, parent_path),
            .module = top,
            .parent = parent_idx,
        });

        // Allocate signals for ports + var_decls
        for (top.ports) |p| {
            const w = signalWidthFromType(self, p.ty);
            const hier = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ parent_path, self.arena.str(p.name) });
            defer self.gpa.free(hier);
            const sid = try self.allocSig(hier, self.arena.str(p.name), w);
            try self.instances.items[inst_idx].sig_map.put(self.gpa, p.name, sid);
        }
        for (top.body) |it| {
            switch (it) {
                .var_decl => |vd| {
                    const w: u32 = if (vd.ty) |t| signalWidthFromType(self, t) else 32;
                    const hier = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ parent_path, self.arena.str(vd.name) });
                    defer self.gpa.free(hier);
                    const sid = try self.allocSig(hier, self.arena.str(vd.name), w);
                    try self.instances.items[inst_idx].sig_map.put(self.gpa, vd.name, sid);
                    if (vd.init) |e| {
                        const v = try self.evalExprInInstance(e, inst_idx);
                        self.signals.items[sid].value = v;
                        self.signals.items[sid].last_value = v;
                    }
                },
                else => {},
            }
        }

        // Recurse into instances
        for (top.body) |it| {
            switch (it) {
                .instance => |inst| {
                    const sub_mod = self.sema.modules.get(inst.module_name) orelse continue;
                    const sub_path = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ parent_path, self.arena.str(inst.inst_name) });
                    defer self.gpa.free(sub_path);
                    const sub_idx = try self.elaborate(sub_mod, sub_path, inst_idx);
                    // Connect ports: alias submodule port signals → caller signals.
                    var pi: usize = 0;
                    for (inst.port_args) |arg| {
                        // Look up sub-port name.
                        const port_name: ast.StrId = if (arg.name) |n| n else blk: {
                            // Positional: use submodule's i-th port.
                            if (pi >= sub_mod.ports.len) break :blk 0;
                            const pn = sub_mod.ports[pi].name;
                            pi += 1;
                            break :blk pn;
                        };
                        if (port_name == 0) continue;
                        const sub_sig = self.instances.items[sub_idx].sig_map.get(port_name) orelse continue;
                        // Initial value pull for inputs from caller signal.
                        const v = try self.evalExprInInstance(arg.value, inst_idx);
                        self.signals.items[sub_sig].value = v;
                        self.signals.items[sub_sig].last_value = v;
                        // Store the back-reference for propagation.
                        try self.port_links.append(self.gpa, .{
                            .sub_sig = sub_sig,
                            .caller_inst = inst_idx,
                            .caller_expr = arg.value,
                            .dir = portDir(sub_mod, port_name),
                        });
                    }
                },
                else => {},
            }
        }

        // Collect processes (initial / always)
        for (top.body) |it| {
            switch (it) {
                .initial => |b| {
                    try self.processes.append(self.gpa, .{
                        .kind = .initial,
                        .instance_idx = inst_idx,
                        .block = b,
                        .sensitivity = &.{},
                    });
                },
                .always => |ab| {
                    const kind: ProcessKind = switch (ab.kind) {
                        .always_ff => .always_ff,
                        .always_comb, .always_latch => .always_comb,
                        .always => if (ab.sensitivity.len > 0) .always_ff else .always_comb,
                    };
                    try self.processes.append(self.gpa, .{
                        .kind = kind,
                        .instance_idx = inst_idx,
                        .block = ab.body,
                        .sensitivity = ab.sensitivity,
                    });
                },
                .assign => |a| {
                    // Treat continuous assigns as 0-sensitivity always_comb.
                    var stmts = try self.arena.allocator().alloc(ast.Stmt, 1);
                    stmts[0] = .{ .assign = a };
                    const blk = try self.arena.create(ast.Block);
                    blk.* = .{ .stmts = stmts, .span = a.span };
                    try self.processes.append(self.gpa, .{
                        .kind = .always_comb,
                        .instance_idx = inst_idx,
                        .block = blk,
                        .sensitivity = &.{},
                    });
                },
                else => {},
            }
        }

        return inst_idx;
    }

    pub fn run(self: *EventSim, unit: *const ast.Unit) !void {
        // Find top
        const top_id = try self.arena.intern(self.opts.top_name);
        var top: ?*ast.Module = null;
        for (unit.items) |it| switch (it) {
            .module => |m| if (m.name == top_id) {
                top = m;
                break;
            },
            else => {},
        };
        if (top == null) {
            try self.out.print("svpp: module '{s}' not found\n", .{self.opts.top_name});
            return;
        }

        _ = try self.elaborate(top.?, self.opts.top_name, null);

        // Find clock signal
        if (self.opts.clock_name) |clkn| {
            const clk_id = try self.arena.intern(clkn);
            if (self.instances.items[0].sig_map.get(clk_id)) |sid| {
                self.clk_sig = sid;
                self.signals.items[sid].value = .{ .int = 0 };
            }
        }

        try self.openVcd();

        // Run initial blocks until first delay
        for (self.processes.items) |*p| {
            if (p.kind == .initial) try self.stepInitial(p);
        }
        try self.settleComb();
        try self.dumpVcdAt(self.sim_time);

        const half: u64 = @max(self.opts.period / 2, 1);
        var cycle: u64 = 0;
        while (cycle < self.opts.cycles and !self.finished) : (cycle += 1) {
            // Advance to next half-period: rising edge first.
            self.sim_time += half;
            // Wake initial blocks whose delay elapsed
            for (self.processes.items) |*p| {
                if (p.kind == .initial and !p.done and p.waiting_until <= self.sim_time) {
                    try self.stepInitial(p);
                }
            }
            // Toggle clock to high
            if (self.clk_sig) |sid| {
                self.signals.items[sid].value = .{ .int = 1 };
                try self.fireAlwaysFf(.posedge);
                try self.settleComb();
                try self.dumpVcdAt(self.sim_time);
            }
            if (self.finished) break;

            // Falling edge half.
            self.sim_time += half;
            for (self.processes.items) |*p| {
                if (p.kind == .initial and !p.done and p.waiting_until <= self.sim_time) {
                    try self.stepInitial(p);
                }
            }
            if (self.clk_sig) |sid| {
                self.signals.items[sid].value = .{ .int = 0 };
                try self.fireAlwaysFf(.negedge);
                try self.settleComb();
                try self.dumpVcdAt(self.sim_time);
            }
        }

        try self.closeVcd();
    }

    fn fireAlwaysFf(self: *EventSim, edge: ast.EdgeKind) !void {
        for (self.processes.items) |*p| {
            if (p.kind != .always_ff) continue;
            var matched = false;
            for (p.sensitivity) |s| {
                if (s.edge == edge) {
                    matched = true;
                    break;
                }
                if (s.edge == .level) matched = true;
            }
            if (matched) {
                _ = try self.runBlock(p.block, p.instance_idx);
            }
            if (self.finished) return;
        }
    }

    fn settleComb(self: *EventSim) !void {
        var iter: u32 = 0;
        while (iter < 64) : (iter += 1) {
            var changed = false;
            for (self.signals.items) |*s| s.last_value = s.value;
            try self.propagatePorts(.input);
            for (self.processes.items) |*p| {
                if (p.kind != .always_comb) continue;
                _ = try self.runBlock(p.block, p.instance_idx);
                if (self.finished) return;
            }
            try self.propagatePorts(.output);
            for (self.signals.items) |*s| {
                if (s.last_value.toInt() != s.value.toInt()) changed = true;
            }
            if (!changed) break;
        }
    }

    fn propagatePorts(self: *EventSim, dir_filter: ast.PortDir) !void {
        for (self.port_links.items) |link| {
            if (link.dir != dir_filter) continue;
            switch (link.dir) {
                .input => {
                    const v = try self.evalExprInInstance(link.caller_expr, link.caller_inst);
                    self.signals.items[link.sub_sig].value = v;
                },
                .output => {
                    const v = self.signals.items[link.sub_sig].value;
                    try self.assignTarget(link.caller_expr, v, link.caller_inst);
                },
                .inout => {},
            }
        }
    }

    fn stepInitial(self: *EventSim, p: *Process) !void {
        // First, run any pending embedded-body from a prior `#N body` that has just elapsed.
        if (p.pending_body) |body| {
            p.pending_body = null;
            const ctrl = try self.execStmt(body.*, p.instance_idx);
            if (ctrl == .finished or self.finished) {
                self.finished = true;
                p.done = true;
                return;
            }
        }
        const stmts = p.block.stmts;
        var i: u32 = p.pc;
        while (i < stmts.len) : (i += 1) {
            const s = stmts[i];
            if (s == .delay) {
                const v = try self.evalExprInInstance(s.delay.amount, p.instance_idx);
                p.waiting_until = self.sim_time + @as(u64, @intCast(@max(v.toInt(), 0)));
                p.pc = i + 1;
                p.pending_body = s.delay.body;
                return;
            }
            const ctrl = try self.execStmt(s, p.instance_idx);
            if (ctrl == .finished or self.finished) {
                self.finished = true;
                p.done = true;
                return;
            }
            if (ctrl == .ret) break;
        }
        p.done = true;
        p.pc = @intCast(stmts.len);
    }

    const Control = enum { normal, brk, cont, ret, finished };

    fn runBlock(self: *EventSim, b: *ast.Block, inst_idx: u32) anyerror!Control {
        for (b.stmts) |s| {
            const c = try self.execStmt(s, inst_idx);
            if (c != .normal) return c;
            if (self.finished) return .finished;
        }
        return .normal;
    }

    fn execStmt(self: *EventSim, s: ast.Stmt, inst_idx: u32) anyerror!Control {
        switch (s) {
            .expr => |e| _ = try self.evalExprInInstance(e, inst_idx),
            .var_decl => |vd| {
                if (self.instances.items[inst_idx].sig_map.get(vd.name) == null) {
                    const w: u32 = if (vd.ty) |t| signalWidthFromType(self, t) else 32;
                    const hier = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ self.instances.items[inst_idx].name, self.arena.str(vd.name) });
                    defer self.gpa.free(hier);
                    const sid = try self.allocSig(hier, self.arena.str(vd.name), w);
                    try self.instances.items[inst_idx].sig_map.put(self.gpa, vd.name, sid);
                    if (vd.init) |e| {
                        const v = try self.evalExprInInstance(e, inst_idx);
                        self.signals.items[sid].value = v;
                    }
                } else if (vd.init) |e| {
                    const v = try self.evalExprInInstance(e, inst_idx);
                    if (self.instances.items[inst_idx].sig_map.get(vd.name)) |sid| self.signals.items[sid].value = v;
                }
            },
            .assign, .nb_assign => |a| {
                const v = try self.evalExprInInstance(a.value, inst_idx);
                try self.assignTarget(a.target, v, inst_idx);
            },
            .if_ => |is| {
                const c = try self.evalExprInInstance(is.cond, inst_idx);
                if (c.toBool()) return self.runBlock(is.then_branch, inst_idx);
                if (is.else_branch) |eb| return self.runBlock(eb, inst_idx);
            },
            .case_ => |cs| {
                const v = try self.evalExprInInstance(cs.scrutinee, inst_idx);
                for (cs.arms) |a| {
                    for (a.values) |valex| {
                        const av = try self.evalExprInInstance(valex, inst_idx);
                        if (av.toInt() == v.toInt()) return self.runBlock(a.body, inst_idx);
                    }
                }
                if (cs.default) |d| return self.runBlock(d, inst_idx);
            },
            .for_ => |fs| {
                if (fs.init_decl) |vd| _ = try self.execStmt(.{ .var_decl = vd }, inst_idx);
                if (fs.init_expr) |e| _ = try self.evalExprInInstance(e, inst_idx);
                while (true) {
                    if (fs.cond) |c| {
                        const cv = try self.evalExprInInstance(c, inst_idx);
                        if (!cv.toBool()) break;
                    }
                    const ctrl = try self.runBlock(fs.body, inst_idx);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (fs.step) |st| _ = try self.evalExprInInstance(st, inst_idx);
                }
            },
            .while_ => |ws| {
                while (true) {
                    const cv = try self.evalExprInInstance(ws.cond, inst_idx);
                    if (!cv.toBool()) break;
                    const ctrl = try self.runBlock(ws.body, inst_idx);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                }
            },
            .return_ => return .ret,
            .break_ => return .brk,
            .continue_ => return .cont,
            .skip => {},
            .block => |b| return self.runBlock(b, inst_idx),
            .delay => |d| {
                // Inside non-initial blocks: just advance time.
                const v = try self.evalExprInInstance(d.amount, inst_idx);
                self.sim_time += @intCast(@max(v.toInt(), 0));
                if (d.body) |body| return self.execStmt(body.*, inst_idx);
            },
            .forever_ => |fs| {
                var iters: u32 = 0;
                while (iters < 10_000) : (iters += 1) {
                    const ctrl = try self.runBlock(fs.body, inst_idx);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                    if (self.finished) return .finished;
                }
            },
            .repeat_ => |rs| {
                const n = (try self.evalExprInInstance(rs.count, inst_idx)).toInt();
                var i: i64 = 0;
                while (i < n) : (i += 1) {
                    const ctrl = try self.runBlock(rs.body, inst_idx);
                    if (ctrl == .brk) break;
                    if (ctrl == .ret or ctrl == .finished) return ctrl;
                }
            },
            .assert_ => |as| {
                const v = try self.evalExprInInstance(as.cond, inst_idx);
                if (!v.toBool()) {
                    try self.out.print("[ASSERT @{d}] ", .{self.sim_time});
                    if (as.msg) |m| {
                        if (m.kind == .call and m.kind.call.callee.kind == .ident) {
                            const cname = self.arena.str(m.kind.call.callee.kind.ident);
                            if (cname.len > 0 and cname[0] == '$') {
                                try self.systemDisplay(m.kind.call.args, inst_idx, true);
                            } else {
                                _ = try self.evalExprInInstance(m, inst_idx);
                                try self.out.writeByte('\n');
                            }
                        } else {
                            const mv = try self.evalExprInInstance(m, inst_idx);
                            switch (mv) {
                                .str => |ss| try self.out.writeAll(ss),
                                else => try self.out.print("{d}", .{mv.toInt()}),
                            }
                            try self.out.writeByte('\n');
                        }
                    } else try self.out.writeAll("assertion failed\n");
                    if (as.severity == .fatal) {
                        self.finished = true;
                        return .finished;
                    }
                }
            },
            .match_ => {},
            .yield_, .await_ => {},
            .fork_ => |fk| {
                // For 3.0 the event-sim runs branches sequentially (cooperative).
                for (fk.branches) |b| _ = try self.runBlock(b, inst_idx);
                _ = fk.join;
            },
            .wait_ => |e| _ = try self.evalExprInInstance(e, inst_idx),
            .disable_ => {},
        }
        return .normal;
    }

    fn assignTarget(self: *EventSim, t: *ast.Expr, v: Value, inst_idx: u32) !void {
        switch (t.kind) {
            .ident => |n| {
                if (self.instances.items[inst_idx].sig_map.get(n)) |sid| {
                    self.signals.items[sid].value = v;
                    return;
                }
            },
            else => {},
        }
    }

    fn evalExprInInstance(self: *EventSim, e: *ast.Expr, inst_idx: u32) anyerror!Value {
        return switch (e.kind) {
            .int_lit => |il| .{ .int = @intCast(il.value) },
            .sized_lit => |sl| .{ .int = @intCast(sl.value) },
            .real_lit => |r| .{ .int = @intFromFloat(r) },
            .string_lit => |id| .{ .str = self.arena.str(id) },
            .char_lit => |c| .{ .int = c },
            .bool_lit => |b| .{ .boolean = b },
            .unsized_fill => |k| .{ .int = if (k == .one) -1 else 0 },
            .ident => |n| blk: {
                if (self.instances.items[inst_idx].sig_map.get(n)) |sid| break :blk self.signals.items[sid].value;
                const text = self.arena.str(n);
                if (text.len > 0 and text[0] == '$') {
                    // 0-arg $-builtin (e.g., $time, $random, $urandom).
                    if (std.mem.eql(u8, text, "$time")) break :blk .{ .int = @intCast(self.sim_time) };
                    if (std.mem.eql(u8, text, "$random") or std.mem.eql(u8, text, "$urandom")) {
                        self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                        break :blk .{ .int = @intCast(@as(u32, @truncate(self.rand_state >> 32))) };
                    }
                    break :blk .{ .int = 0 };
                }
                if (self.sema.global.symbols.get(n)) |sym| {
                    switch (sym.kind) {
                        .parameter => |ps| if (ps.value) |val| break :blk .{ .int = val },
                        .enum_member => |em| break :blk .{ .int = em.value },
                        else => {},
                    }
                }
                break :blk .{ .int = 0 };
            },
            .path => |p| blk: {
                if (p.len >= 2) {
                    if (self.sema.enums.get(p[0])) |einfo| {
                        for (einfo.members) |m| if (m.name == p[1]) break :blk .{ .int = m.value };
                    }
                }
                break :blk .{ .int = 0 };
            },
            .binary => |b| {
                const l = (try self.evalExprInInstance(b.lhs, inst_idx)).toInt();
                const r = (try self.evalExprInInstance(b.rhs, inst_idx)).toInt();
                return switch (b.op) {
                    .add => .{ .int = l + r },
                    .sub => .{ .int = l - r },
                    .mul => .{ .int = l * r },
                    .div => .{ .int = if (r == 0) 0 else @divTrunc(l, r) },
                    .mod => .{ .int = if (r == 0) 0 else @rem(l, r) },
                    .band => .{ .int = l & r },
                    .bor => .{ .int = l | r },
                    .bxor => .{ .int = l ^ r },
                    .shl, .ashl => .{ .int = l << @as(u6, @intCast(@min(r, 63))) },
                    .shr, .ashr => .{ .int = l >> @as(u6, @intCast(@min(r, 63))) },
                    .eq => .{ .boolean = l == r },
                    .neq => .{ .boolean = l != r },
                    .lt => .{ .boolean = l < r },
                    .gt => .{ .boolean = l > r },
                    .le => .{ .boolean = l <= r },
                    .ge => .{ .boolean = l >= r },
                    .land => .{ .boolean = (l != 0) and (r != 0) },
                    .lor => .{ .boolean = (l != 0) or (r != 0) },
                    .pow => blk: {
                        var acc: i64 = 1;
                        var k: i64 = 0;
                        while (k < r) : (k += 1) acc *= l;
                        break :blk .{ .int = acc };
                    },
                    .impl => .{ .boolean = (l == 0) or (r != 0) },
                };
            },
            .unary => |u| {
                const x = (try self.evalExprInInstance(u.operand, inst_idx)).toInt();
                return switch (u.op) {
                    .plus => .{ .int = x },
                    .minus => .{ .int = -x },
                    .lnot => .{ .boolean = x == 0 },
                    .bnot => .{ .int = ~x },
                    .redand => .{ .int = if (x == -1) 1 else 0 },
                    .redor => .{ .int = if (x != 0) 1 else 0 },
                    .redxor => blk: {
                        var z: u64 = @bitCast(x);
                        var p: u64 = 0;
                        while (z != 0) : (z >>= 1) p ^= (z & 1);
                        break :blk .{ .int = @intCast(p) };
                    },
                };
            },
            .call => |c| try self.evalCall(c, inst_idx),
            .cond => |co| blk: {
                const c = try self.evalExprInInstance(co.cond, inst_idx);
                break :blk if (c.toBool()) try self.evalExprInInstance(co.then_e, inst_idx) else try self.evalExprInInstance(co.else_e, inst_idx);
            },
            .coalesce => |co| blk: {
                const lhs = try self.evalExprInInstance(co.lhs, inst_idx);
                if (lhs == .none) break :blk try self.evalExprInInstance(co.rhs, inst_idx);
                break :blk lhs;
            },
            .paren => |p| try self.evalExprInInstance(p, inst_idx),
            .some => |inner| try self.evalExprInInstance(inner, inst_idx),
            .none => Value.none,
            .index, .slice, .field, .qfield, .pipe, .cast, .concat, .repl, .struct_lit, .array_lit, .variant_lit, .match => .{ .int = 0 },
        };
    }

    fn evalCall(self: *EventSim, c: ast.Call, inst_idx: u32) anyerror!Value {
        if (c.callee.kind == .ident) {
            const name = self.arena.str(c.callee.kind.ident);
            if ((std.mem.eql(u8, name, "__svpp_assign") or std.mem.eql(u8, name, "__svpp_nbassign")) and c.args.len == 2) {
                const v = try self.evalExprInInstance(c.args[1], inst_idx);
                try self.assignTarget(c.args[0], v, inst_idx);
                return v;
            }
            if (std.mem.eql(u8, name, "$display") or std.mem.eql(u8, name, "$write") or std.mem.eql(u8, name, "$monitor") or std.mem.eql(u8, name, "$strobe")) {
                try self.systemDisplay(c.args, inst_idx, true);
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$finish") or std.mem.eql(u8, name, "$stop")) {
                self.finished = true;
                return .{ .int = 0 };
            }
            if (std.mem.eql(u8, name, "$time")) return .{ .int = @intCast(self.sim_time) };
            if (std.mem.eql(u8, name, "$clog2") and c.args.len == 1) {
                const v = (try self.evalExprInInstance(c.args[0], inst_idx)).toInt();
                if (v <= 1) return .{ .int = 0 };
                var x: u64 = @intCast(v - 1);
                var k: i64 = 0;
                while (x > 0) : (x >>= 1) k += 1;
                return .{ .int = k };
            }
            if (std.mem.eql(u8, name, "$random") or std.mem.eql(u8, name, "$urandom")) {
                self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                return .{ .int = @intCast(@as(u32, @truncate(self.rand_state >> 32))) };
            }
            if (std.mem.eql(u8, name, "$urandom_range") and c.args.len >= 1) {
                self.rand_state = self.rand_state *% 6364136223846793005 +% 1442695040888963407;
                const r = @as(u32, @truncate(self.rand_state >> 32));
                if (c.args.len == 1) {
                    const hi = (try self.evalExprInInstance(c.args[0], inst_idx)).toInt();
                    const span: u64 = if (hi >= 0) @intCast(hi + 1) else 1;
                    return .{ .int = @intCast(@as(u64, r) % span) };
                }
                const lo = (try self.evalExprInInstance(c.args[0], inst_idx)).toInt();
                const hi = (try self.evalExprInInstance(c.args[1], inst_idx)).toInt();
                const span: u64 = if (hi >= lo) @intCast(hi - lo + 1) else 1;
                return .{ .int = @intCast(@as(i64, lo) + @as(i64, @intCast(@as(u64, r) % span))) };
            }
            if (std.mem.eql(u8, name, "$dumpfile") or std.mem.eql(u8, name, "$dumpvars") or std.mem.eql(u8, name, "$dumpall") or std.mem.eql(u8, name, "$dumpoff") or std.mem.eql(u8, name, "$dumpon")) {
                return .{ .int = 0 };
            }
            // user fn
            if (self.sema.fns.get(c.callee.kind.ident)) |fdecl| {
                return self.callUserFn(fdecl, c.args, inst_idx);
            }
        }
        return .{ .int = 0 };
    }

    fn callUserFn(self: *EventSim, f: *ast.FnDecl, args: []const *ast.Expr, inst_idx: u32) anyerror!Value {
        // Bind params as fresh signals in a synthetic instance frame? Simpler:
        // create a temporary dictionary stored in a stack slot of the caller.
        var locals = std.AutoHashMapUnmanaged(ast.StrId, Value){};
        defer locals.deinit(self.gpa);
        const n = @min(args.len, f.params.len);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const v = try self.evalExprInInstance(args[i], inst_idx);
            try locals.put(self.gpa, f.params[i].name, v);
        }
        // Naive: walk body looking for return at top level only.
        var ret: Value = .{ .int = 0 };
        for (f.body.stmts) |s| {
            switch (s) {
                .return_ => |rs| {
                    if (rs.value) |e| ret = try self.evalExprInInstance(e, inst_idx);
                    return ret;
                },
                else => _ = try self.execStmt(s, inst_idx),
            }
        }
        return ret;
    }

    fn systemDisplay(self: *EventSim, args: []const *ast.Expr, inst_idx: u32, newline: bool) !void {
        if (args.len == 0) {
            if (newline) try self.out.writeAll("\n");
            return;
        }
        const fmt_v = try self.evalExprInInstance(args[0], inst_idx);
        const fmt: []const u8 = switch (fmt_v) {
            .str => |s| s,
            else => "",
        };
        var arg_idx: usize = 1;
        var i: usize = 0;
        while (i < fmt.len) {
            const c = fmt[i];
            if (c == '%' and i + 1 < fmt.len) {
                var j: usize = i + 1;
                while (j < fmt.len and fmt[j] >= '0' and fmt[j] <= '9') j += 1;
                if (j >= fmt.len) {
                    try self.out.writeByte('%');
                    i += 1;
                    continue;
                }
                const spec = fmt[j];
                i = j + 1;
                if (arg_idx < args.len) {
                    const v = try self.evalExprInInstance(args[arg_idx], inst_idx);
                    arg_idx += 1;
                    switch (spec) {
                        'd', 'D' => try self.out.print("{d}", .{v.toInt()}),
                        'b', 'B' => try self.out.print("{b}", .{@as(u64, @bitCast(v.toInt()))}),
                        'h', 'H', 'x', 'X' => try self.out.print("{x}", .{@as(u64, @bitCast(v.toInt()))}),
                        'o', 'O' => try self.out.print("{o}", .{@as(u64, @bitCast(v.toInt()))}),
                        's', 'S' => switch (v) {
                            .str => |s| try self.out.writeAll(s),
                            else => try self.out.print("{d}", .{v.toInt()}),
                        },
                        'c' => try self.out.print("{c}", .{@as(u8, @intCast(v.toInt() & 0xff))}),
                        '%' => try self.out.writeByte('%'),
                        else => try self.out.print("%{c}", .{spec}),
                    }
                }
            } else if (c == '\\' and i + 1 < fmt.len) {
                const esc = fmt[i + 1];
                i += 2;
                switch (esc) {
                    'n' => try self.out.writeByte('\n'),
                    't' => try self.out.writeByte('\t'),
                    'r' => try self.out.writeByte('\r'),
                    '\\' => try self.out.writeByte('\\'),
                    '"' => try self.out.writeByte('"'),
                    else => try self.out.writeByte(esc),
                }
            } else {
                try self.out.writeByte(c);
                i += 1;
            }
        }
        while (arg_idx < args.len) : (arg_idx += 1) {
            const v = try self.evalExprInInstance(args[arg_idx], inst_idx);
            try self.out.writeByte(' ');
            switch (v) {
                .str => |s| try self.out.writeAll(s),
                else => try self.out.print("{d}", .{v.toInt()}),
            }
        }
        if (newline) try self.out.writeAll("\n");
    }

    // ---------- VCD ----------

    fn openVcd(self: *EventSim) !void {
        const path = self.opts.vcd_path orelse return;
        const f = try std.fs.cwd().createFile(path, .{ .truncate = true });
        self.vcd_writer = f;
        // Write header.
        const hdr = "$version svpp 2.0.0 $end\n$timescale 1ns $end\n";
        try f.writeAll(hdr);
        try f.writeAll("$scope module ");
        try f.writeAll(self.opts.top_name);
        try f.writeAll(" $end\n");
        for (self.signals.items) |s| {
            var buf: [256]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "$var wire {d} {s} {s} $end\n", .{ s.width, s.vcd_id, s.short }) catch continue;
            try f.writeAll(line);
        }
        try f.writeAll("$upscope $end\n$enddefinitions $end\n");
        try f.writeAll("#0\n$dumpvars\n");
        for (self.signals.items) |s| {
            try writeVcdValue(f, s.value, s.width, s.vcd_id);
        }
        try f.writeAll("$end\n");
    }

    fn dumpVcdAt(self: *EventSim, t: u64) !void {
        const f = self.vcd_writer orelse return;
        var any_change = false;
        for (self.signals.items) |*s| {
            if (s.vcd_last.toInt() != s.value.toInt()) {
                if (!any_change) {
                    var tbuf: [32]u8 = undefined;
                    const tline = std.fmt.bufPrint(&tbuf, "#{d}\n", .{t}) catch continue;
                    try f.writeAll(tline);
                    any_change = true;
                }
                try writeVcdValue(f, s.value, s.width, s.vcd_id);
                s.vcd_last = s.value;
            }
        }
    }

    fn closeVcd(self: *EventSim) !void {
        if (self.vcd_writer) |f| {
            var tbuf: [32]u8 = undefined;
            const tline = std.fmt.bufPrint(&tbuf, "#{d}\n", .{self.sim_time}) catch return;
            try f.writeAll(tline);
        }
    }
};

fn writeVcdValue(f: std.fs.File, v: Value, width: u32, id: []const u8) !void {
    if (width == 1) {
        const bit: u8 = if (v.toInt() & 1 == 1) '1' else '0';
        var line: [16]u8 = undefined;
        const out = std.fmt.bufPrint(&line, "{c}{s}\n", .{ bit, id }) catch return;
        try f.writeAll(out);
    } else {
        var buf: [128]u8 = undefined;
        const u: u64 = @bitCast(v.toInt());
        var bits_buf: [64]u8 = undefined;
        var bi: usize = 0;
        var i: u32 = width;
        while (i > 0) : (i -= 1) {
            const b: u8 = @intCast((u >> @as(u6, @intCast(i - 1))) & 1);
            bits_buf[bi] = if (b == 1) '1' else '0';
            bi += 1;
        }
        const line = std.fmt.bufPrint(&buf, "b{s} {s}\n", .{ bits_buf[0..bi], id }) catch return;
        try f.writeAll(line);
    }
}

fn signalWidthFromType(self: *EventSim, te: *ast.TypeExpr) u32 {
    return switch (te.kind) {
        .named => |n| blk: {
            const t = self.arena.str(n.name);
            if (std.mem.eql(u8, t, "logic") or std.mem.eql(u8, t, "bit") or std.mem.eql(u8, t, "wire") or std.mem.eql(u8, t, "reg") or std.mem.eql(u8, t, "bool")) break :blk 1;
            if (std.mem.eql(u8, t, "byte")) break :blk 8;
            if (std.mem.eql(u8, t, "int") or std.mem.eql(u8, t, "uint")) break :blk 32;
            if (std.mem.eql(u8, t, "longint")) break :blk 64;
            break :blk 32;
        },
        .vector => |v| blk: {
            const msb = sema_mod.evalConstInt(v.msb) orelse 0;
            const lsb = sema_mod.evalConstInt(v.lsb) orelse 0;
            const w: i64 = if (msb >= lsb) msb - lsb + 1 else lsb - msb + 1;
            break :blk @intCast(w);
        },
        .array => 32,
        .optional => 32,
        .generic_inst => 32,
        .inferred => 1,
    };
}

fn portDir(m: *ast.Module, name: ast.StrId) ast.PortDir {
    for (m.ports) |p| if (p.name == name) return p.dir;
    return .input;
}
