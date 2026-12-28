const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Database = @import("../core/database.zig");
const History = @import("../acp/synth.zig").ProjectHistory;
const theme = @import("theme.zig");
const w = @import("widgets.zig");

const Picker = @This();
const max_rows: usize = 10;
const box_width: u16 = 76;
const pad: u16 = 2;

allocator: std.mem.Allocator,
arena: ?std.heap.ArenaAllocator = null,
open: bool = false,
startup: bool = false,
rows: []const Row = &.{},
selected: ?usize = null,
scroll: usize = 0,
visible: usize = max_rows,

const Row = union(enum) {
    repository: []const u8,
    checkout: struct { label: []const u8, parent: ?[]const u8, available: bool },
    session: struct { info: History.Session, current: bool },

    fn selectable(self: Row) bool {
        return self == .session and self.session.info.available;
    }
};

const Direction = enum { up, down };

pub fn init(allocator: std.mem.Allocator) Picker {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Picker) void {
    self.close();
}

pub fn close(self: *Picker) void {
    if (self.arena) |*arena| arena.deinit();
    self.* = init(self.allocator);
}

/// Takes ownership of the history's arena, including on error.
pub fn showProjects(self: *Picker, owned: std.heap.ArenaAllocator, history: History, current: []const u8, startup: bool) !void {
    var arena = owned;
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    var previous: ?i64 = null;
    for (history.checkouts) |checkout| {
        if (checkout.repository_id == null or checkout.repository_id != previous) {
            try rows.append(a, .{ .repository = checkout.repository_name });
            previous = checkout.repository_id;
        }
        const state = switch (checkout.availability) {
            .missing => "[missing] ",
            .unavailable => "[unavailable] ",
            .present => if (checkout.detached) "[detached HEAD] " else "",
        };
        const basename = std.fs.path.basename(checkout.root);
        const name = if (basename.len == 0) checkout.root else basename;
        const label = if (checkout.availability == .present and checkout.branch != null)
            try std.fmt.allocPrint(a, "[{s}] {s}", .{ checkout.branch.?, name })
        else
            try std.fmt.allocPrint(a, "{s}{s}", .{ state, name });
        try rows.append(a, .{ .checkout = .{
            .label = label,
            .parent = std.fs.path.dirname(checkout.root),
            .available = checkout.availability == .present,
        } });
        for (checkout.sessions) |info| {
            var session = info;
            session.available = checkout.availability == .present and session.available;
            try rows.append(a, .{ .session = .{ .info = session, .current = std.mem.eql(u8, current, session.handle) } });
        }
    }
    self.showRows(arena, rows.items, startup);
}

pub fn showLegacy(self: *Picker, sessions: []const Database.SessionInfo, current: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rows = try a.alloc(Row, sessions.len);
    for (sessions, rows) |info, *row| row.* = .{ .session = .{
        .info = .{ .handle = try a.dupe(u8, info.public_id), .title = try a.dupe(u8, info.title), .live = info.live },
        .current = std.mem.eql(u8, info.public_id, current),
    } };
    self.showRows(arena, rows, false);
}

fn showRows(self: *Picker, arena: std.heap.ArenaAllocator, rows: []const Row, startup: bool) void {
    self.close();
    self.arena = arena;
    self.rows = rows;
    self.open = true;
    self.startup = startup;
    var first: ?usize = null;
    for (rows, 0..) |row, i| {
        if (!row.selectable()) continue;
        if (first == null) first = i;
        if (row.session.current) {
            first = i;
            break;
        }
    }
    self.selected = first;
    self.clampScroll();
}

pub fn selectedSession(self: *const Picker) ?History.Session {
    const i = self.selected orelse return null;
    return if (self.rows[i].selectable()) self.rows[i].session.info else null;
}

pub const Action = enum { none, cancel, choose };

pub fn handleKey(self: *Picker, key: vaxis.Key) Action {
    if (key.matches(vaxis.Key.escape, .{})) return .cancel;
    if (key.matches(vaxis.Key.enter, .{})) return if (self.selectedSession() != null) .choose else .none;
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) self.move(.up);
    if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) self.move(.down);
    if (key.matches(vaxis.Key.page_up, .{})) self.page(.up);
    if (key.matches(vaxis.Key.page_down, .{})) self.page(.down);
    return .none;
}

fn move(self: *Picker, direction: Direction) void {
    const next = switch (direction) {
        .down => blk: {
            const start = if (self.selected) |i| i + 1 else self.scroll;
            for (start..self.rows.len) |i| {
                if (self.rows[i].selectable()) break :blk i;
            }
            return;
        },
        .up => blk: {
            var i = self.selected orelse @min(self.scroll + self.visible, self.rows.len);
            while (i > 0) {
                i -= 1;
                if (self.rows[i].selectable()) break :blk i;
            }
            return;
        },
    };
    self.selected = next;
    self.clampScroll();
}

fn page(self: *Picker, direction: Direction) void {
    const step = @max(self.visible -| 1, 1);
    self.scroll = switch (direction) {
        .up => self.scroll -| step,
        .down => @min(self.scroll + step, self.rows.len -| self.visible),
    };
    if (self.selected) |i| {
        if (i < self.scroll or i >= self.scroll + self.visible) self.selected = null;
    }
}

fn clampScroll(self: *Picker) void {
    self.scroll = @min(self.scroll, self.rows.len -| self.visible);
    if (self.selected) |i| {
        self.scroll = @min(self.scroll, i);
        if (i >= self.scroll + self.visible) self.scroll = i - self.visible + 1;
    }
}

pub const Drawn = struct {
    surface: vxfw.Surface,
    origin: struct { row: u16, col: u16 },
};

pub fn draw(self: *Picker, ctx: vxfw.DrawContext, parent: vxfw.Widget, size: vxfw.Size) !?Drawn {
    if (!self.open or size.width < 24 or size.height < 7) return null;
    self.visible = @min(max_rows, size.height - 6);
    self.clampScroll();
    const rows = @min(self.rows.len, self.visible);
    const height: u16 = @intCast(@max(rows, 1) + 6);
    const width = @min(box_width, size.width - 4);
    const surface = try w.surfaceClamped(ctx.arena, parent, .{ .width = width, .height = height });
    w.fill(surface, theme.card.cell);

    _ = w.writeText(surface, pad, 1, clip("Projects and sessions", width - 2 * pad - 4), theme.on_card(theme.fg).bold().cell);
    w.writeTextRight(surface, 1, pad, "esc", theme.on_card(theme.fg_dim).cell);
    if (rows == 0) _ = w.writeText(surface, pad, 3, "nothing saved yet", theme.on_card(theme.fg_dim).cell);

    for (self.rows[self.scroll..][0..rows], self.scroll..) |entry, i| {
        const row: u16 = @intCast(3 + i - self.scroll);
        const chosen = i == self.selected;
        const base = if (chosen) theme.card.withBg(theme.surface_alt) else theme.card;
        if (chosen) {
            w.fillRow(surface, row, 1, width - 2, base.cell);
            _ = w.writeText(surface, 1, row, w.block_rule, base.withFg(theme.accent).cell);
        }
        switch (entry) {
            .repository => |name| _ = w.writeText(surface, pad, row, clip(name, width - 2 * pad), base.withFg(theme.fg).bold().cell),
            .checkout => |checkout| {
                const end = width - pad;
                const x = w.writeText(surface, pad + 2, row, clip(checkout.label, end - pad - 2), base.withFg(if (checkout.available) theme.accent_alt else theme.fg_dim).cell);
                if (checkout.parent) |directory| {
                    if (end -| x > 5) {
                        const col = w.writeText(surface, x, row, " · ", base.withFg(theme.fg_dim).cell);
                        _ = w.writeText(surface, col, row, clip(directory, end -| col), base.withFg(theme.fg_dim).cell);
                    }
                }
            },
            .session => |session| {
                const info = session.info;
                const badge: []const u8 = if (!info.available) "unavailable" else if (info.has_open_todos and info.live) "running · open todos" else if (info.has_open_todos) "open todos" else if (info.live) "running" else "";
                const badge_width = w.textWidth(badge);
                var col: u16 = pad + 4;
                if (session.current) _ = w.writeText(surface, col - 2, row, "•", base.withFg(theme.success).cell);
                const show_handle = info.title.len == 0 or width >= 60;
                const show_badge = badge_width > 0 and width -| (col + pad + badge_width) >= 9;
                const end = if (show_badge) width - pad - badge_width - 1 else width - pad;
                if (show_handle) {
                    col = w.writeText(surface, col, row, clip(info.handle, end -| col), base.withFg(if (info.available) theme.accent_alt else theme.fg_dim).cell) + 2;
                }
                if (info.title.len > 0) _ = w.writeText(surface, col, row, clip(info.title, end -| col), base.withFg(if (info.available) theme.fg else theme.fg_dim).cell);
                if (show_badge) w.writeTextRight(surface, row, pad, badge, base.withFg(theme.fg_dim).cell);
            },
        }
    }

    const hint: []const u8 = if (self.selectedSession() != null) "↑↓ select   enter open   PgUp/Dn scroll" else "PgUp/Dn scroll   ↑↓ select";
    _ = w.writeText(surface, pad, height - 2, clip(hint, width - 2 * pad), theme.on_card(theme.fg_dim).cell);
    return .{ .surface = surface, .origin = .{ .row = (size.height - height) / 2, .col = (size.width - width) / 2 } };
}

fn clip(text: []const u8, width: u16) []const u8 {
    var it = vaxis.unicode.graphemeIterator(text);
    var left = width;
    var end: usize = 0;
    while (it.next()) |grapheme| {
        const bytes = grapheme.bytes(text);
        const cells: u16 = vaxis.gwidth.gwidth(bytes, .unicode);
        if (cells > left) break;
        left -= cells;
        end += bytes.len;
    }
    return text[0..end];
}

test "group headings and missing checkouts cannot be opened" {
    const testing = std.testing;
    var picker = init(testing.allocator);
    defer picker.deinit();
    const arena: std.heap.ArenaAllocator = .init(testing.allocator);
    try picker.showProjects(arena, .{ .checkouts = &.{
        .{ .root = "/repo", .repository_id = 1, .repository_name = "repo", .branch = "main", .availability = .present, .sessions = &.{
            .{ .handle = "ses_main", .title = "main" },
        } },
        .{ .root = "/topic", .repository_id = 1, .repository_name = "repo", .availability = .missing, .sessions = &.{
            .{ .handle = "ses_topic", .title = "topic" },
        } },
        .{ .root = "/other", .repository_id = 2, .repository_name = "other", .availability = .present, .sessions = &.{
            .{ .handle = "ses_other", .title = "other" },
        } },
    } }, "ses_main", false);
    try testing.expectEqual(@as(usize, 8), picker.rows.len);
    try testing.expectEqualStrings("[missing] topic", picker.rows[3].checkout.label);
    try testing.expectEqualStrings("ses_main", picker.selectedSession().?.handle);
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.down });
    try testing.expectEqualStrings("ses_other", picker.selectedSession().?.handle);
    try testing.expectEqual(Action.choose, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.up });
    try testing.expectEqualStrings("ses_main", picker.selectedSession().?.handle);
}

test "the cursor clamps and the window follows it" {
    var picker = init(std.testing.allocator);
    const rows: [15]Row = @splat(.{ .session = .{ .current = false, .info = .{ .handle = "ses", .title = "" } } });
    picker.rows = &rows;
    picker.selected = 0;
    picker.move(.up);
    try std.testing.expectEqual(@as(?usize, 0), picker.selected);
    for (0..12) |_| picker.move(.down);
    try std.testing.expectEqual(@as(?usize, 12), picker.selected);
    try std.testing.expectEqual(@as(usize, 12 - max_rows + 1), picker.scroll);
    for (0..99) |_| picker.move(.down);
    try std.testing.expectEqual(@as(?usize, 14), picker.selected);
}

test "paging keeps unavailable history browsable without selecting it" {
    const testing = std.testing;
    var picker = init(testing.allocator);
    var rows: [24]Row = @splat(.{ .session = .{ .current = false, .info = .{
        .handle = "ses_missing",
        .title = "",
        .available = false,
    } } });
    rows[0].session.info.available = true;
    picker.rows = &rows;
    picker.selected = 0;
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.page_down });
    try testing.expectEqual(max_rows - 1, picker.scroll);
    try testing.expect(picker.selectedSession() == null);
    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    picker.move(.down);
    try testing.expect(picker.selectedSession() == null);
    picker.move(.up);
    try testing.expectEqual(@as(?usize, 0), picker.selected);
    try testing.expectEqual(@as(usize, 0), picker.scroll);
}

test "the box fits its viewport, however many sessions" {
    const testing = std.testing;
    const Dummy = struct {
        fn drawFn(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            unreachable;
        }
    };
    var userdata: u8 = 0;
    const widget: vxfw.Widget = .{ .userdata = &userdata, .drawFn = Dummy.drawFn };
    const rows: [30]Row = @splat(.{ .session = .{ .current = false, .info = .{
        .handle = "ses_0000",
        .title = "a session",
        .has_open_todos = true,
        .live = true,
    } } });
    for ([_]usize{ 0, 1, 9, 10, 11, 30 }) |count| {
        var picker = init(testing.allocator);
        picker.rows = rows[0..count];
        picker.open = true;
        var height: u16 = 0;
        while (height <= 40) : (height += 3) {
            var width: u16 = 0;
            while (width <= 120) : (width += 9) {
                var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena_state.deinit();
                const ctx: vxfw.DrawContext = .{
                    .arena = arena_state.allocator(),
                    .min = .{},
                    .max = .{ .width = width, .height = height },
                    .cell_size = .{ .width = 10, .height = 20 },
                };
                if (try picker.draw(ctx, widget, .{ .width = width, .height = height })) |box| {
                    try testing.expect(box.surface.size.width <= width);
                    try testing.expect(box.surface.size.height <= height);
                }
            }
        }
    }
}
