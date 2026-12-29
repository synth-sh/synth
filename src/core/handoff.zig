const std = @import("std");
const Todo = @import("todo.zig");

pub const Notes = struct {
    goal: []const u8 = "",
    changes: []const u8 = "",
    blockers: []const u8 = "",
    next_action: []const u8 = "",
};

pub const editor_heading_hint = "Keep the Goal, Changes, Blockers, and Next action headings. Edit the text below them.";

const sections = [_]struct { heading: []const u8, field: []const u8 }{
    .{ .heading = "## Goal", .field = "goal" },
    .{ .heading = "## Changes", .field = "changes" },
    .{ .heading = "## Blockers", .field = "blockers" },
    .{ .heading = "## Next action", .field = "next_action" },
};

fn sectionIndex(line: []const u8) ?usize {
    for (sections, 0..) |section, i| {
        if (std.mem.eql(u8, section.heading, std.mem.trimEnd(u8, line, " \t"))) return i;
    }
    return null;
}

pub fn editorText(arena: std.mem.Allocator, notes: Notes) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    inline for (sections, 0..) |section, i| {
        if (i != 0) try out.writer.writeAll("\n\n");
        try out.writer.writeAll(section.heading);
        const body = std.mem.trim(u8, @field(notes, section.field), "\r\n");
        if (body.len != 0) {
            try out.writer.writeByte('\n');
            var lines = std.mem.splitScalar(u8, body, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trimEnd(u8, raw, "\r");
                try out.writer.writeByte('\n');
                if (sectionIndex(std.mem.trimStart(u8, line, "\\")) != null) try out.writer.writeByte('\\');
                try out.writer.writeAll(line);
            }
        }
    }
    return std.mem.trimEnd(u8, try out.toOwnedSlice(), " \t\r\n");
}

pub fn parseEditorText(arena: std.mem.Allocator, text: []const u8) !Notes {
    if (text.len > 16 * 1024) return error.HandoffTooLong;
    var bodies: [sections.len]?std.ArrayList(u8) = @splat(null);
    var active: ?usize = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (sectionIndex(line)) |i| {
            if (bodies[i] != null) return error.InvalidHandoffMarkdown;
            bodies[i] = .empty;
            active = i;
        } else if (active) |i| {
            const escaped = std.mem.trimStart(u8, line, "\\");
            const content = if (escaped.len < line.len and sectionIndex(escaped) != null) line[1..] else line;
            try bodies[i].?.appendSlice(arena, content);
            try bodies[i].?.append(arena, '\n');
        } else if (std.mem.trim(u8, line, " \t").len != 0) return error.InvalidHandoffMarkdown;
    }
    var notes: Notes = .{};
    inline for (sections, 0..) |section, i| {
        const body = bodies[i] orelse return error.InvalidHandoffMarkdown;
        @field(notes, section.field) = std.mem.trim(u8, body.items, "\n");
    }
    try (Draft{ .notes = notes }).validate();
    return notes;
}

test "handoff editor round-trips Markdown notes and escapes reserved headings" {
    const testing = std.testing;
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const blank = try editorText(arena, .{});
    try testing.expectEqualStrings("## Goal\n\n## Changes\n\n## Blockers\n\n## Next action", blank);
    try testing.expectEqualDeep(Notes{}, try parseEditorText(arena, blank));

    const notes: Notes = .{
        .goal = "Ship the docs",
        .changes = "- Added an example\n- Quoted heading:\n## Goal\n\\## Changes\n\n### Details\n`${var}`",
        .next_action = "Check the build",
    };
    const markdown = try editorText(arena, notes);
    try testing.expectEqualDeep(notes, try parseEditorText(arena, markdown));
    const crlf = try std.mem.replaceOwned(u8, arena, markdown, "\n", "\r\n");
    try testing.expectEqualDeep(notes, try parseEditorText(arena, crlf));
    try testing.expectError(error.InvalidHandoffMarkdown, parseEditorText(arena, "## Goal\nMissing sections"));
    const duplicate = try std.fmt.allocPrint(arena, "{s}\n\n## Goal", .{blank});
    try testing.expectError(error.InvalidHandoffMarkdown, parseEditorText(arena, duplicate));
}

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
