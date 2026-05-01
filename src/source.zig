//! Source file management and span/location utilities.
const std = @import("std");

pub const FileId = u32;

pub const Span = struct {
    file: FileId,
    start: u32,
    end: u32,

    pub fn merge(a: Span, b: Span) Span {
        return .{
            .file = a.file,
            .start = @min(a.start, b.start),
            .end = @max(a.end, b.end),
        };
    }

    pub const dummy: Span = .{ .file = 0, .start = 0, .end = 0 };
};

pub const Loc = struct { line: u32, col: u32 };

pub const SourceFile = struct {
    name: []const u8,
    text: []const u8,
    line_starts: []const u32,

    pub fn locOf(self: SourceFile, off: u32) Loc {
        // binary search line_starts
        var lo: usize = 0;
        var hi: usize = self.line_starts.len;
        while (lo + 1 < hi) {
            const mid = (lo + hi) / 2;
            if (self.line_starts[mid] <= off) lo = mid else hi = mid;
        }
        return .{
            .line = @intCast(lo + 1),
            .col = @intCast(off - self.line_starts[lo] + 1),
        };
    }

    pub fn lineSlice(self: SourceFile, line: u32) []const u8 {
        if (line == 0 or line > self.line_starts.len) return "";
        const start = self.line_starts[line - 1];
        const end: u32 = if (line < self.line_starts.len)
            self.line_starts[line] - 1
        else
            @intCast(self.text.len);
        const e = if (end > start and self.text[end - 1] == '\r') end - 1 else end;
        return self.text[start..e];
    }
};

pub const SourceManager = struct {
    gpa: std.mem.Allocator,
    files: std.ArrayList(SourceFile),

    pub fn init(gpa: std.mem.Allocator) SourceManager {
        return .{ .gpa = gpa, .files = .empty };
    }

    pub fn deinit(self: *SourceManager) void {
        for (self.files.items) |f| {
            self.gpa.free(f.name);
            self.gpa.free(f.text);
            self.gpa.free(f.line_starts);
        }
        self.files.deinit(self.gpa);
    }

    pub fn add(self: *SourceManager, name: []const u8, text: []const u8) !FileId {
        const name_dup = try self.gpa.dupe(u8, name);
        const text_dup = try self.gpa.dupe(u8, text);
        var ls: std.ArrayList(u32) = .empty;
        defer ls.deinit(self.gpa);
        try ls.append(self.gpa, 0);
        for (text_dup, 0..) |c, i| {
            if (c == '\n') try ls.append(self.gpa, @intCast(i + 1));
        }
        const file: SourceFile = .{
            .name = name_dup,
            .text = text_dup,
            .line_starts = try ls.toOwnedSlice(self.gpa),
        };
        try self.files.append(self.gpa, file);
        return @intCast(self.files.items.len - 1);
    }

    pub fn loadFile(self: *SourceManager, path: []const u8) !FileId {
        const f = try std.fs.cwd().openFile(path, .{});
        defer f.close();
        const data = try f.readToEndAlloc(self.gpa, 1 << 24);
        defer self.gpa.free(data);
        return self.add(path, data);
    }

    pub fn get(self: *const SourceManager, id: FileId) *const SourceFile {
        return &self.files.items[id];
    }
};
