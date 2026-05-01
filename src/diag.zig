//! Diagnostic engine.
const std = @import("std");
const source = @import("source.zig");

pub const Severity = enum { @"error", warning, note };

pub const Diagnostic = struct {
    severity: Severity,
    code: []const u8,
    message: []const u8,
    span: source.Span,
};

pub const Engine = struct {
    gpa: std.mem.Allocator,
    sm: *const source.SourceManager,
    list: std.ArrayList(Diagnostic),
    errors: u32 = 0,

    pub fn init(gpa: std.mem.Allocator, sm: *const source.SourceManager) Engine {
        return .{ .gpa = gpa, .sm = sm, .list = .empty };
    }

    pub fn deinit(self: *Engine) void {
        for (self.list.items) |d| self.gpa.free(d.message);
        self.list.deinit(self.gpa);
    }

    pub fn report(
        self: *Engine,
        severity: Severity,
        code: []const u8,
        span: source.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        try self.list.append(self.gpa, .{
            .severity = severity,
            .code = code,
            .message = msg,
            .span = span,
        });
        if (severity == .@"error") self.errors += 1;
    }

    pub fn err(
        self: *Engine,
        code: []const u8,
        span: source.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        return self.report(.@"error", code, span, fmt, args);
    }

    pub fn warn(
        self: *Engine,
        code: []const u8,
        span: source.Span,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        return self.report(.warning, code, span, fmt, args);
    }

    pub fn hasErrors(self: *const Engine) bool {
        return self.errors > 0;
    }

    pub fn render(self: *const Engine, w: *std.io.Writer) !void {
        for (self.list.items) |d| {
            const file = self.sm.get(d.span.file);
            const loc = file.locOf(d.span.start);
            const sev = switch (d.severity) {
                .@"error" => "error",
                .warning => "warning",
                .note => "note",
            };
            try w.print("{s}:{d}:{d}: {s}[{s}]: {s}\n", .{
                file.name, loc.line, loc.col, sev, d.code, d.message,
            });
            const line = file.lineSlice(loc.line);
            try w.print("  {s}\n  ", .{line});
            var i: u32 = 1;
            while (i < loc.col) : (i += 1) try w.writeByte(' ');
            const span_len = if (d.span.end > d.span.start) d.span.end - d.span.start else 1;
            var j: u32 = 0;
            while (j < span_len) : (j += 1) try w.writeByte('^');
            try w.writeByte('\n');
        }
    }
};
