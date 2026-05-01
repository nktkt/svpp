//! Minimal Language Server Protocol implementation for svpp (3.0).
//!
//! Supported messages:
//!   - initialize / initialized
//!   - shutdown / exit
//!   - textDocument/didOpen
//!   - textDocument/didChange (full-document syncs only)
//!   - textDocument/didSave
//!   - textDocument/publishDiagnostics (server → client)
//!
//! The server reads framed JSON-RPC over stdin and writes responses to stdout.
//! Diagnostics are produced by running the lexer + parser + sema passes against
//! the document text whenever it changes.
const std = @import("std");
const svpp = @import("svpp.zig");
const source = @import("source.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const sema_mod = @import("sema.zig");
const ast = @import("ast.zig");
const diag = @import("diag.zig");

pub fn run(gpa: std.mem.Allocator) !void {
    var stdin_buf: [16 * 1024]u8 = undefined;
    var stdout_buf: [16 * 1024]u8 = undefined;
    var stderr_buf: [4096]u8 = undefined;
    var stdin_r = std.fs.File.stdin().reader(&stdin_buf);
    var stdout_w = std.fs.File.stdout().writer(&stdout_buf);
    var stderr_w = std.fs.File.stderr().writer(&stderr_buf);
    const r = &stdin_r.interface;
    const w = &stdout_w.interface;
    const err = &stderr_w.interface;
    defer w.flush() catch {};
    defer err.flush() catch {};

    var docs: std.StringHashMapUnmanaged([]const u8) = .{};
    defer {
        var it = docs.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            gpa.free(kv.value_ptr.*);
        }
        docs.deinit(gpa);
    }
    var initialized = false;

    while (true) {
        const msg = readMessage(gpa, r) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        defer gpa.free(msg);
        var parsed = std.json.parseFromSlice(std.json.Value, gpa, msg, .{}) catch |e| {
            try err.print("svpp lsp: bad JSON: {s}\n", .{@errorName(e)});
            continue;
        };
        defer parsed.deinit();
        const root = parsed.value;
        if (root != .object) continue;
        const obj = root.object;
        const method_v = obj.get("method") orelse continue;
        if (method_v != .string) continue;
        const method = method_v.string;
        const id_v = obj.get("id");

        if (std.mem.eql(u8, method, "initialize")) {
            try writeResponse(gpa, w, id_v, "{\"capabilities\":{\"textDocumentSync\":1,\"diagnosticProvider\":{\"interFileDependencies\":false,\"workspaceDiagnostics\":false}},\"serverInfo\":{\"name\":\"svpp-lsp\",\"version\":\"3.0.0\"}}");
            initialized = true;
            continue;
        }
        if (std.mem.eql(u8, method, "initialized")) continue;
        if (std.mem.eql(u8, method, "shutdown")) {
            try writeResponse(gpa, w, id_v, "null");
            continue;
        }
        if (std.mem.eql(u8, method, "exit")) break;
        if (!initialized) continue;

        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            const params = (obj.get("params") orelse continue);
            if (params != .object) continue;
            const td = params.object.get("textDocument") orelse continue;
            if (td != .object) continue;
            const uri_v = td.object.get("uri") orelse continue;
            const text_v = td.object.get("text") orelse continue;
            if (uri_v != .string or text_v != .string) continue;
            try storeDoc(gpa, &docs, uri_v.string, text_v.string);
            try publishDiagnostics(gpa, w, uri_v.string, text_v.string);
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/didChange")) {
            const params = (obj.get("params") orelse continue);
            if (params != .object) continue;
            const td = params.object.get("textDocument") orelse continue;
            if (td != .object) continue;
            const uri_v = td.object.get("uri") orelse continue;
            const changes = params.object.get("contentChanges") orelse continue;
            if (uri_v != .string or changes != .array) continue;
            // Full-document sync: take the last change's `text`.
            if (changes.array.items.len == 0) continue;
            const last = changes.array.items[changes.array.items.len - 1];
            if (last != .object) continue;
            const text_v = last.object.get("text") orelse continue;
            if (text_v != .string) continue;
            try storeDoc(gpa, &docs, uri_v.string, text_v.string);
            try publishDiagnostics(gpa, w, uri_v.string, text_v.string);
            continue;
        }
        if (std.mem.eql(u8, method, "textDocument/didSave")) {
            const params = (obj.get("params") orelse continue);
            if (params != .object) continue;
            const td = params.object.get("textDocument") orelse continue;
            if (td != .object) continue;
            const uri_v = td.object.get("uri") orelse continue;
            if (uri_v != .string) continue;
            const stored = docs.get(uri_v.string) orelse continue;
            try publishDiagnostics(gpa, w, uri_v.string, stored);
            continue;
        }
    }
}

fn storeDoc(gpa: std.mem.Allocator, docs: *std.StringHashMapUnmanaged([]const u8), uri: []const u8, text: []const u8) !void {
    if (docs.fetchRemove(uri)) |old| {
        gpa.free(old.key);
        gpa.free(old.value);
    }
    const k = try gpa.dupe(u8, uri);
    const v = try gpa.dupe(u8, text);
    try docs.put(gpa, k, v);
}

fn readMessage(gpa: std.mem.Allocator, r: *std.io.Reader) ![]u8 {
    // Read headers until \r\n\r\n
    var content_len: usize = 0;
    var line_buf: [256]u8 = undefined;
    while (true) {
        const line = try readLine(r, &line_buf);
        if (line.len == 0) break;
        const prefix = "Content-Length:";
        if (std.mem.startsWith(u8, line, prefix)) {
            const rest = std.mem.trim(u8, line[prefix.len..], " \t");
            content_len = try std.fmt.parseInt(usize, rest, 10);
        }
    }
    const body = try gpa.alloc(u8, content_len);
    try r.readSliceAll(body);
    return body;
}

fn readLine(r: *std.io.Reader, buf: []u8) ![]const u8 {
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        const c = try r.takeByte();
        if (c == '\r') {
            const n = try r.takeByte();
            if (n != '\n') return error.UnexpectedNewline;
            return buf[0..i];
        }
        buf[i] = c;
    }
    return error.LineTooLong;
}

fn writeResponse(gpa: std.mem.Allocator, w: *std.io.Writer, id: ?std.json.Value, result_json: []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |v| switch (v) {
        .integer => try body.writer(gpa).print("{d}", .{v.integer}),
        .string => {
            try body.append(gpa, '"');
            try body.appendSlice(gpa, v.string);
            try body.append(gpa, '"');
        },
        else => try body.appendSlice(gpa, "null"),
    } else try body.appendSlice(gpa, "null");
    try body.appendSlice(gpa, ",\"result\":");
    try body.appendSlice(gpa, result_json);
    try body.append(gpa, '}');
    try w.print("Content-Length: {d}\r\n\r\n", .{body.items.len});
    try w.writeAll(body.items);
    try w.flush();
}

fn writeNotification(gpa: std.mem.Allocator, w: *std.io.Writer, method: []const u8, params_json: []const u8) !void {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"");
    try body.appendSlice(gpa, method);
    try body.appendSlice(gpa, "\",\"params\":");
    try body.appendSlice(gpa, params_json);
    try body.append(gpa, '}');
    try w.print("Content-Length: {d}\r\n\r\n", .{body.items.len});
    try w.writeAll(body.items);
    try w.flush();
}

fn publishDiagnostics(gpa: std.mem.Allocator, w: *std.io.Writer, uri: []const u8, text: []const u8) !void {
    var sm = source.SourceManager.init(gpa);
    defer sm.deinit();
    const file_id = try sm.add("doc.svpp", text);
    var diags = diag.Engine.init(gpa, &sm);
    defer diags.deinit();

    const tokens = lexer.tokenize(gpa, file_id, sm.get(file_id).text, &diags) catch null;
    var arena = ast.Arena.init(gpa);
    defer arena.deinit();
    if (tokens) |toks| {
        defer gpa.free(toks);
        const u = parser.parse(&arena, file_id, sm.get(file_id).text, toks, &diags) catch null;
        if (u) |pu| {
            var sema = sema_mod.Sema.init(gpa, &arena, &diags);
            defer sema.deinit();
            sema.run(&pu) catch {};
        }
    }

    // Build diagnostics JSON
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, "{\"uri\":\"");
    try escapeJsonInto(&buf, gpa, uri);
    try buf.appendSlice(gpa, "\",\"diagnostics\":[");
    for (diags.list.items, 0..) |d, i| {
        if (i > 0) try buf.append(gpa, ',');
        const file = sm.get(d.span.file);
        const loc = file.locOf(d.span.start);
        const end_loc = file.locOf(d.span.end);
        const sev: u8 = switch (d.severity) {
            .@"error" => 1,
            .warning => 2,
            .note => 3,
        };
        try buf.writer(gpa).print(
            "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":{d},\"code\":\"{s}\",\"source\":\"svpp\",\"message\":\"",
            .{ loc.line - 1, loc.col - 1, end_loc.line - 1, end_loc.col - 1, sev, d.code },
        );
        try escapeJsonInto(&buf, gpa, d.message);
        try buf.appendSlice(gpa, "\"}");
    }
    try buf.appendSlice(gpa, "]}");
    try writeNotification(gpa, w, "textDocument/publishDiagnostics", buf.items);
}

fn escapeJsonInto(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| switch (c) {
        '"' => try buf.appendSlice(gpa, "\\\""),
        '\\' => try buf.appendSlice(gpa, "\\\\"),
        '\n' => try buf.appendSlice(gpa, "\\n"),
        '\r' => try buf.appendSlice(gpa, "\\r"),
        '\t' => try buf.appendSlice(gpa, "\\t"),
        else => try buf.append(gpa, c),
    };
}
