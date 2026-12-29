const std = @import("std");
const Todo = @import("todo.zig");

pub const Notes = struct {
    goal: []const u8 = "",
    changes: []const u8 = "",
    blockers: []const u8 = "",
    next_action: []const u8 = "",
};

pub const Draft = struct {
    notes: Notes,
    checks: []const []const u8 = &.{},

    pub fn validate(self: Draft) !void {
        if (self.checks.len > 8) return error.HandoffTooLong;
        for ([_][]const u8{ self.notes.goal, self.notes.changes, self.notes.blockers, self.notes.next_action }) |field| {
            if (field.len > 512) return error.HandoffTooLong;
        }
        for (self.checks) |command| {
            if (command.len == 0) return error.EmptyCheck;
            if (command.len > 512) return error.HandoffTooLong;
        }
    }
};

pub const Check = struct {
    command: []const u8,
    status: enum { passed, failed, unverified },
    result: []const u8 = "",
};

pub fn previewBytes(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

pub const View = struct {
    notes: Notes,
    checks: []const Check,
    todos: []const Todo.Item,

    pub fn print(self: View, out: *std.Io.Writer) !void {
        try out.print("Goal: {s}\nChanges: {s}\nBlockers: {s}\nNext action: {s}\n", .{
            self.notes.goal, self.notes.changes, self.notes.blockers, self.notes.next_action,
        });
        var open: usize = 0;
        for (self.todos) |item| {
            if (item.status == .done) continue;
            open += 1;
            if (open > 5) continue;
            const excerpt = previewBytes(item.text, 160);
            try out.print("  Open todo: {s}{s}\n", .{ excerpt, if (excerpt.len < item.text.len) "…" else "" });
        }
        if (open > 5) try out.print("  {d} more open todos\n", .{open - 5});
        for (self.checks) |check| {
            try out.print("  {s}: {s}\n", .{ @tagName(check.status), check.command });
            if (check.result.len != 0) try out.print("    {s}\n", .{check.result});
        }
    }
};
