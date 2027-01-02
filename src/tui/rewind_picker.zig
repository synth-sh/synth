//! Choose a saved prompt and preview what rewinding it would change.

const std = @import("std");
const testing = std.testing;

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Mirror = @import("../acp/mirror.zig");
const synth = @import("../acp/synth.zig");
const theme = @import("theme.zig");
const w = @import("widgets.zig");

const Picker = @This();

/// Rows visible at once, before the list scrolls.
const max_rows: usize = 12;
/// Box width, clamped to the terminal when it is smaller.
const box_width: u16 = 76;
/// Left and right padding inside the box.
const pad: u16 = 2;

const Stage = enum { closed, turns, confirm };

stage: Stage = .closed,
/// The list was asked for, and opens when it arrives.
requested: bool = false,
cursor: usize = 0,
scroll: usize = 0,
allocator: std.mem.Allocator,
/// Newest first, in `arena`.
turns: []const synth.Checkpoint = &.{},
/// What going back to `chosen` puts back, in `arena`.
files: []const synth.RewindFile = &.{},
mode: synth.RewindMode = .conversation,
has_state: bool = false,
revision: synth.RewindRevision = .{ .generation = 0, .next_seq = 0 },
chosen: u64 = 0,
arena: std.heap.ArenaAllocator,

pub fn init(allocator: std.mem.Allocator) Picker {
    return .{ .allocator = allocator, .arena = .init(allocator) };
}

pub fn deinit(self: *Picker) void {
    self.arena.deinit();
}

pub fn isOpen(self: *const Picker) bool {
    return self.stage != .closed;
}

/// Open on `turns`, newest first, which are copied.
pub fn show(self: *Picker, turns: []const synth.Checkpoint) !void {
    self.requested = false;
    _ = self.arena.reset(.retain_capacity);
    const arena = self.arena.allocator();
    const copies = try arena.alloc(synth.Checkpoint, turns.len);
    for (turns, copies) |turn, *copy| copy.* = .{
        .seq = turn.seq,
        .prompt = try arena.dupe(u8, turn.prompt),
        .files = turn.files,
    };
    self.turns = copies;
    self.files = &.{};
    self.cursor = 0;
    self.scroll = 0;
    self.stage = .turns;
}

/// What going back to `seq` would put back, to confirm. Ignored unless it is
/// the turn asked about.
pub fn preview(self: *Picker, seq: u64, result: synth.RewindResult) !void {
    if (self.stage != .turns or seq != self.chosen or self.cursor >= self.turns.len or self.turns[self.cursor].seq != seq) return;
    const arena = self.arena.allocator();
    const copies = try arena.alloc(synth.RewindFile, result.files.len);
    for (result.files, copies) |file, *copy| copy.* = .{
        .path = try arena.dupe(u8, file.path),
        .removed = file.removed,
        .changed = file.changed,
    };
    self.files = copies;
    self.mode = if (copies.len != 0 and self.turns[self.cursor].files != 0) .both else .conversation;
    self.has_state = result.has_state;
    self.revision = result.revision;
    self.stage = .confirm;
}

pub fn close(self: *Picker) void {
    self.stage = .closed;
    self.requested = false;
}

pub const Action = union(enum) {
    none,
    cancel,
    /// Ask what going back to the server's `seq` would put back.
    preview: u64,
    /// Go back to it.
    rewind: struct { seq: u64, choice: Mirror.RewindChoice },
};

pub fn handleKey(self: *Picker, key: vaxis.Key) Action {
    switch (self.stage) {
        .closed => return .none,
        .turns => {
            if (key.matches(vaxis.Key.escape, .{})) return .cancel;
            if (key.matches(vaxis.Key.up, .{}) or key.matches('p', .{ .ctrl = true })) self.move(-1);
            if (key.matches(vaxis.Key.down, .{}) or key.matches('n', .{ .ctrl = true })) self.move(1);
            if (key.matches(vaxis.Key.enter, .{}) and self.cursor < self.turns.len) {
                self.chosen = self.turns[self.cursor].seq;
                return .{ .preview = self.chosen };
            }
            return .none;
        },
        .confirm => {
            if (key.matches(vaxis.Key.escape, .{})) {
                self.stage = .turns;
                return .none;
            }
            if (self.files.len != 0) {
                if (key.matches(vaxis.Key.left, .{})) self.mode = switch (self.mode) {
                    .files => .both,
                    .conversation => .files,
                    .both => .conversation,
                };
                if (key.matches(vaxis.Key.right, .{})) self.mode = switch (self.mode) {
                    .files => .conversation,
                    .conversation => .both,
                    .both => .files,
                };
            }
            if (key.matches(vaxis.Key.enter, .{})) return .{ .rewind = .{
                .seq = self.chosen,
                .choice = .{ .mode = self.mode, .revision = self.revision },
            } };
            return .none;
        },
    }
}

fn move(self: *Picker, delta: i32) void {
    if (self.turns.len == 0) return;
    var at: i32 = @intCast(self.cursor);
    at += delta;
    if (at < 0 or at >= @as(i32, @intCast(self.turns.len))) return;
    self.cursor = @intCast(at);
    if (self.cursor < self.scroll) self.scroll = self.cursor;
    if (self.cursor >= self.scroll + max_rows) self.scroll = self.cursor - max_rows + 1;
}

pub const Drawn = struct {
    surface: vxfw.Surface,
    origin: struct { row: u16, col: u16 },
};

pub fn draw(self: *Picker, ctx: vxfw.DrawContext, parent: vxfw.Widget, size: vxfw.Size) !?Drawn {
    if (self.stage == .closed) return null;

    const listed = switch (self.stage) {
        .closed => unreachable,
        .turns => self.turns.len - self.scroll,
        .confirm => if (self.mode.restoresFiles()) self.files.len else 0,
    };
    const chrome: u16 = if (self.stage == .confirm) 11 else 6;
    if (size.width < 40 or size.height <= chrome) return null;
    const row_limit = if (self.stage == .confirm) @min(max_rows, size.height - chrome) else max_rows;
    const visible: u16 = @intCast(@min(listed, row_limit));
    const height: u16 = chrome + @max(visible, 1);
    if (size.height < height) return null;

    const width = @min(box_width, size.width -| 4);
    const origin_row = (size.height -| height) / 2;
    const origin_col = (size.width -| width) / 2;
    const surface = try w.surfaceClamped(ctx.arena, parent, .{ .width = width, .height = height });
    w.fill(surface, theme.card.cell);
    w.writeTextRight(surface, 1, pad, "esc", theme.on_card(theme.fg_dim).cell);

    const first_row: u16 = 3;
    const hint_row = height - 2;
    switch (self.stage) {
        .closed => unreachable,
        .turns => {
            _ = w.writeText(surface, pad, 1, "Go back to before", theme.on_card(theme.fg).bold().cell);
            for (0..visible) |i| {
                const turn = self.turns[self.scroll + i];
                const y: u16 = @intCast(first_row + i);
                const chosen = self.scroll + i == self.cursor;
                const base = if (chosen) theme.card.withBg(theme.surface_alt) else theme.card;
                if (chosen) w.fillRow(surface, y, 1, width - 2, base.cell);

                const count = try std.fmt.allocPrint(ctx.arena, "{d} file{s}", .{ turn.files, if (turn.files == 1) "" else "s" });
                const room = (width -| pad * 2) -| w.textWidth(count) -| 2;
                const prompt = if (turn.prompt.len > 0) turn.prompt else "(no prompt)";
                _ = w.writeText(surface, pad, y, try fit(ctx.arena, prompt, room), base.withFg(theme.fg).cell);
                w.writeTextRight(surface, y, pad, count, base.withFg(theme.fg_muted).cell);
            }
            var hint = w.writeText(surface, pad, hint_row, "enter", theme.on_card(theme.fg_muted).bold().cell);
            hint = w.writeText(surface, hint, hint_row, " choose   ", theme.on_card(theme.fg_dim).cell);
            hint = w.writeText(surface, hint, hint_row, "↑↓", theme.on_card(theme.fg_muted).bold().cell);
            _ = w.writeText(surface, hint, hint_row, " move", theme.on_card(theme.fg_dim).cell);
        },
        .confirm => {
            const title = switch (self.mode) {
                .files => "Files only",
                .conversation => "Conversation only",
                .both => "Files and conversation",
            };
            _ = w.writeText(surface, pad, 1, title, theme.on_card(theme.fg).bold().cell);
            _ = w.writeText(surface, pad, first_row, if (self.mode.dropsConversation())
                "Drop this prompt and later turns."
            else
                "Conversation stays as it is.", theme.on_card(theme.fg_dim).cell);
            if (!self.mode.restoresFiles()) _ = w.writeText(surface, pad, first_row + 1, "Files will not be changed.", theme.on_card(theme.fg_dim).cell);
            if (self.mode.dropsConversation() and !self.has_state) {
                _ = w.writeText(surface, pad, first_row + 2, "Todos and handoff stay as they are.", theme.on_card(theme.warning).cell);
            }
            const first_file = first_row + 3;
            for (self.files[0..visible], 0..) |file, i| {
                const y: u16 = @intCast(first_file + i);
                const verb = if (file.removed) "remove " else "restore";
                const x = w.writeText(surface, pad, y, verb, theme.on_card(if (file.removed) theme.danger else theme.fg_muted).cell);
                const note = if (file.changed) "changed since" else "";
                const room = (width -| pad) -| (x + 1) -| w.textWidth(note) -| 2;
                _ = w.writeText(surface, x + 1, y, try fit(ctx.arena, file.path, room), theme.on_card(theme.fg).cell);
                if (file.changed) w.writeTextRight(surface, y, pad, note, theme.on_card(theme.warning).cell);
            }
            if (self.mode.restoresFiles() and self.files.len > visible) {
                const more = try std.fmt.allocPrint(ctx.arena, "and {d} more", .{self.files.len - visible});
                w.writeTextRight(surface, hint_row - 3, pad, more, theme.on_card(theme.fg_dim).cell);
            }
            const hint = w.writeText(surface, pad, hint_row, "enter", theme.on_card(theme.fg_muted).bold().cell);
            _ = w.writeText(surface, pad, hint_row - 1, "No undo for shell or background work.", theme.on_card(theme.fg_dim).cell);
            _ = w.writeText(surface, pad, hint_row - 2, "Uncheckpointed edits are not undone.", theme.on_card(theme.fg_dim).cell);
            _ = w.writeText(surface, hint, hint_row, if (self.files.len != 0)
                " confirm   ←→ mode   esc back"
            else
                " confirm   esc back", theme.on_card(theme.fg_dim).cell);
        },
    }

    return .{ .surface = surface, .origin = .{ .row = origin_row, .col = origin_col } };
}

/// `text` cut to `width` cells, marked where it was cut.
fn fit(arena: std.mem.Allocator, text: []const u8, width: u16) ![]const u8 {
    if (w.textWidth(text) <= width) return text;
    if (width == 0) return "";
    var used: u16 = 0;
    var end: usize = 0;
    var iter = vaxis.unicode.graphemeIterator(text);
    while (iter.next()) |g| {
        const cells = w.textWidth(g.bytes(text));
        if (used + cells + 1 > width) break;
        used += cells;
        end = g.start + g.len;
    }
    return std.fmt.allocPrint(arena, "{s}…", .{text[0..end]});
}

test "a turn is chosen, its files are shown, and only then put back" {
    var picker: Picker = .init(testing.allocator);
    defer picker.deinit();
    try picker.show(&.{
        .{ .seq = 8, .prompt = "make b", .files = 1 },
        .{ .seq = 2, .prompt = "change a", .files = 2 },
    });

    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.down }));
    const asked = picker.handleKey(.{ .codepoint = vaxis.Key.enter });
    try testing.expectEqual(@as(u64, 2), asked.preview);

    const revision: synth.RewindRevision = .{ .generation = 1, .next_seq = 9 };
    try picker.preview(8, .{ .files = &.{.{ .path = "stale.txt", .removed = false, .changed = false }}, .has_state = true, .revision = revision });
    try testing.expectEqual(Stage.turns, picker.stage);
    try picker.preview(2, .{ .has_state = false, .revision = revision, .files = &.{
        .{ .path = "a.txt", .removed = false, .changed = true },
        .{ .path = "b.txt", .removed = true, .changed = false },
    } });
    try testing.expectEqual(Stage.confirm, picker.stage);
    try testing.expectEqual(synth.RewindMode.both, picker.mode);
    try testing.expectEqual(@as(usize, 2), picker.files.len);

    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.escape }));
    try testing.expectEqual(Stage.turns, picker.stage);
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.enter });
    try picker.preview(2, .{ .files = &.{}, .has_state = true, .revision = revision });
    const rewind = picker.handleKey(.{ .codepoint = vaxis.Key.enter }).rewind;
    try testing.expectEqual(@as(u64, 2), rewind.seq);
    try testing.expectEqual(synth.RewindMode.conversation, rewind.choice.mode);
    try testing.expectEqual(Action.cancel, blk: {
        picker.stage = .turns;
        break :blk picker.handleKey(.{ .codepoint = vaxis.Key.escape });
    });
}
