//! Lexer for SystemVerilog++.
const std = @import("std");
const source = @import("source.zig");
const diag = @import("diag.zig");
const token = @import("token.zig");

pub const Lexer = struct {
    src: []const u8,
    file: source.FileId,
    pos: u32 = 0,
    diags: *diag.Engine,

    pub fn init(file: source.FileId, src: []const u8, diags: *diag.Engine) Lexer {
        return .{ .src = src, .file = file, .diags = diags };
    }

    fn peek(self: *Lexer, off: u32) u8 {
        const i = self.pos + off;
        return if (i < self.src.len) self.src[i] else 0;
    }

    fn at(self: *Lexer, c: u8) bool {
        return self.pos < self.src.len and self.src[self.pos] == c;
    }

    fn span(self: *Lexer, start: u32) source.Span {
        return .{ .file = self.file, .start = start, .end = self.pos };
    }

    fn skipWhitespaceAndComments(self: *Lexer) !void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.peek(1) == '/') {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else if (c == '/' and self.peek(1) == '*') {
                const start = self.pos;
                self.pos += 2;
                var depth: u32 = 1;
                while (self.pos < self.src.len and depth > 0) {
                    if (self.src[self.pos] == '/' and self.peek(1) == '*') {
                        depth += 1;
                        self.pos += 2;
                    } else if (self.src[self.pos] == '*' and self.peek(1) == '/') {
                        depth -= 1;
                        self.pos += 2;
                    } else self.pos += 1;
                }
                if (depth != 0) {
                    try self.diags.err("E0001", self.span(start), "unterminated block comment", .{});
                }
            } else break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isIdentCont(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9') or c == '$';
    }

    fn isDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    fn isHex(c: u8) bool {
        return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }

    fn lexIdentOrKeyword(self: *Lexer) token.Token {
        const start = self.pos;
        while (self.pos < self.src.len and isIdentCont(self.src[self.pos])) self.pos += 1;
        const text = self.src[start..self.pos];
        const kind = token.keyword_map.get(text) orelse .ident;
        return .{ .kind = kind, .span = self.span(start) };
    }

    fn lexNumber(self: *Lexer) !token.Token {
        const start = self.pos;
        // Decimal integer first; might be followed by ' for sized
        while (self.pos < self.src.len and (isDigit(self.src[self.pos]) or self.src[self.pos] == '_')) {
            self.pos += 1;
        }
        // Check for sized literal: <size>'<base><digits>
        if (self.pos < self.src.len and self.src[self.pos] == '\'' and self.pos + 1 < self.src.len) {
            const nch = self.src[self.pos + 1];
            const is_base = nch == 'b' or nch == 'B' or nch == 'h' or nch == 'H' or
                nch == 'o' or nch == 'O' or nch == 'd' or nch == 'D';
            if (is_base) {
                self.pos += 2;
                while (self.pos < self.src.len) {
                    const c = self.src[self.pos];
                    if (isHex(c) or c == '_' or c == 'x' or c == 'X' or c == 'z' or c == 'Z' or c == '?') {
                        self.pos += 1;
                    } else break;
                }
                return .{ .kind = .sized_lit, .span = self.span(start) };
            }
        }
        // Real?
        if (self.pos < self.src.len and self.src[self.pos] == '.' and self.pos + 1 < self.src.len and isDigit(self.src[self.pos + 1])) {
            self.pos += 1;
            while (self.pos < self.src.len and (isDigit(self.src[self.pos]) or self.src[self.pos] == '_')) self.pos += 1;
            if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
                self.pos += 1;
                if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
                while (self.pos < self.src.len and isDigit(self.src[self.pos])) self.pos += 1;
            }
            return .{ .kind = .real_lit, .span = self.span(start) };
        }
        if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
            self.pos += 1;
            if (self.pos < self.src.len and (self.src[self.pos] == '+' or self.src[self.pos] == '-')) self.pos += 1;
            while (self.pos < self.src.len and isDigit(self.src[self.pos])) self.pos += 1;
            return .{ .kind = .real_lit, .span = self.span(start) };
        }
        return .{ .kind = .int_lit, .span = self.span(start) };
    }

    fn lexString(self: *Lexer) !token.Token {
        const start = self.pos;
        self.pos += 1; // consume opening quote
        while (self.pos < self.src.len and self.src[self.pos] != '"') {
            if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 2;
            } else if (self.src[self.pos] == '\n') {
                try self.diags.err("E0002", self.span(start), "unterminated string literal", .{});
                return .{ .kind = .invalid, .span = self.span(start) };
            } else self.pos += 1;
        }
        if (self.pos < self.src.len) self.pos += 1; // closing quote
        return .{ .kind = .string_lit, .span = self.span(start) };
    }

    fn lexChar(self: *Lexer) !token.Token {
        const start = self.pos;
        self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
            self.pos += 2;
        } else if (self.pos < self.src.len) self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '\'') self.pos += 1;
        return .{ .kind = .char_lit, .span = self.span(start) };
    }

    pub fn next(self: *Lexer) !token.Token {
        try self.skipWhitespaceAndComments();
        if (self.pos >= self.src.len) {
            return .{ .kind = .eof, .span = self.span(self.pos) };
        }
        const start = self.pos;
        const c = self.src[self.pos];

        // identifier / keyword
        if (isIdentStart(c)) return self.lexIdentOrKeyword();

        // number
        if (isDigit(c)) return self.lexNumber();

        // string
        if (c == '"') return self.lexString();

        // unsized fill: '0 '1 'x 'z   OR sized literal apostrophe handled inside lexNumber.
        if (c == '\'') {
            const nx = self.peek(1);
            if (nx == '0' or nx == '1' or nx == 'x' or nx == 'X' or nx == 'z' or nx == 'Z') {
                self.pos += 2;
                return .{ .kind = .unsized_fill, .span = self.span(start) };
            }
            // char literal heuristic: 'X' where second char before close is something
            // We try char-literal first if there's a closing apostrophe within 4 chars
            var k: u32 = 1;
            while (k < 4 and self.pos + k < self.src.len) : (k += 1) {
                if (self.src[self.pos + k] == '\'') {
                    return self.lexChar();
                }
                if (self.src[self.pos + k] == '\n') break;
            }
            self.pos += 1;
            return .{ .kind = .tick, .span = self.span(start) };
        }

        // Punctuation / operators
        self.pos += 1;
        const t: token.Kind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbrack,
            ']' => .rbrack,
            ',' => .comma,
            ';' => .semi,
            '.' => .dot,
            '@' => .at,
            '#' => .hash,
            '$' => .dollar,
            ':' => blk: {
                if (self.at(':')) {
                    self.pos += 1;
                    break :blk .dcolon;
                }
                break :blk .colon;
            },
            '?' => blk: {
                if (self.at('.')) {
                    self.pos += 1;
                    break :blk .qdot;
                }
                if (self.at(':')) {
                    self.pos += 1;
                    break :blk .qcolon;
                }
                break :blk .qmark;
            },
            '+' => .plus,
            '-' => .minus,
            '*' => blk: {
                if (self.at('*')) {
                    self.pos += 1;
                    break :blk .starstar;
                }
                break :blk .star;
            },
            '/' => .slash,
            '%' => .percent,
            '~' => .tilde,
            '!' => blk: {
                if (self.at('=')) {
                    self.pos += 1;
                    break :blk .neq;
                }
                break :blk .bang;
            },
            '&' => blk: {
                if (self.at('&')) {
                    self.pos += 1;
                    break :blk .ampamp;
                }
                break :blk .amp;
            },
            '|' => blk: {
                if (self.at('|')) {
                    self.pos += 1;
                    break :blk .pipepipe;
                }
                if (self.at('>')) {
                    self.pos += 1;
                    break :blk .pipe_fwd;
                }
                break :blk .pipe;
            },
            '^' => .caret,
            '=' => blk: {
                if (self.at('=')) {
                    self.pos += 1;
                    if (self.at('>')) {
                        self.pos += 1;
                        break :blk .fatarrow_impl;
                    }
                    break :blk .eq;
                }
                if (self.at('>')) {
                    self.pos += 1;
                    break :blk .arrow;
                }
                break :blk .assign;
            },
            '<' => blk: {
                if (self.at('=')) {
                    self.pos += 1;
                    break :blk .le; // also non-blocking <=
                }
                if (self.at('<')) {
                    self.pos += 1;
                    if (self.at('<')) {
                        self.pos += 1;
                        break :blk .ashl;
                    }
                    break :blk .shl;
                }
                break :blk .lt;
            },
            '>' => blk: {
                if (self.at('=')) {
                    self.pos += 1;
                    break :blk .ge;
                }
                if (self.at('>')) {
                    self.pos += 1;
                    if (self.at('>')) {
                        self.pos += 1;
                        break :blk .ashr;
                    }
                    break :blk .shr;
                }
                break :blk .gt;
            },
            else => .invalid,
        };
        if (t == .invalid) {
            try self.diags.err("E0003", self.span(start), "unexpected character '{c}' (0x{X})", .{ c, c });
        }
        return .{ .kind = t, .span = self.span(start) };
    }

    pub fn tokenize(
        gpa: std.mem.Allocator,
        file: source.FileId,
        src: []const u8,
        diags: *diag.Engine,
    ) ![]token.Token {
        var lx = Lexer.init(file, src, diags);
        var out: std.ArrayList(token.Token) = .empty;
        defer out.deinit(gpa);
        while (true) {
            const tok = try lx.next();
            try out.append(gpa, tok);
            if (tok.kind == .eof) break;
        }
        return out.toOwnedSlice(gpa);
    }
};

pub fn tokenize(
    gpa: std.mem.Allocator,
    file: source.FileId,
    src: []const u8,
    diags: *diag.Engine,
) ![]token.Token {
    return Lexer.tokenize(gpa, file, src, diags);
}

pub fn slice(src: []const u8, span: source.Span) []const u8 {
    return src[span.start..span.end];
}
