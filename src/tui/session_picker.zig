const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Database = @import("../core/database.zig");
const synth = @import("../acp/synth.zig");
const History = synth.ProjectHistory;
const Handoff = synth.SessionHandoff;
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
rows: std.ArrayList(Row) = .empty,
last_ticket: u64 = 0,
selected: ?usize = null,
scroll: usize = 0,
visible: usize = max_rows,
preview: ?Handoff.Preview = null,
preview_arena: ?std.heap.ArenaAllocator = null,
preview_open: bool = false,
preview_ticket: ?u64 = null,
preview_scroll: usize = 0,
preview_max_scroll: usize = 0,
confirm_clear: bool = false,

const Row = union(enum) {
    repository: []const u8,
    checkout: struct { label: []const u8, parent: ?[]const u8, available: bool },
    session: struct { info: History.Session, current: bool },
    older: Older,

    fn selectable(self: Row) bool {
        return switch (self) {
            .session => true,
            .older => true,
            else => false,
        };
    }
};

const Older = struct {
    request: History.PageRequest,
    state: union(enum) { ready, loading: u64, failed } = .ready,
};

const PageLoad = struct { request: History.PageRequest, ticket: u64 };

const Direction = enum { up, down };

pub fn init(allocator: std.mem.Allocator) Picker {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Picker) void {
    self.close();
}

pub fn close(self: *Picker) void {
    self.closePreview();
    if (self.arena) |*arena| arena.deinit();
    self.rows.deinit(self.allocator);
    const last_ticket = self.last_ticket;
    self.* = init(self.allocator);
    self.last_ticket = last_ticket;
}

/// Takes ownership of the history's arena, including on error.
pub fn showProjects(self: *Picker, owned: std.heap.ArenaAllocator, history: History, current: []const u8, startup: bool) !void {
    var arena = owned;
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(self.allocator);
    var previous: ?i64 = null;
    for (history.checkouts) |checkout| {
        if (checkout.repository_id == null or checkout.repository_id != previous) {
            try rows.append(self.allocator, .{ .repository = checkout.repository_name });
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
        try rows.append(self.allocator, .{ .checkout = .{
            .label = label,
            .parent = std.fs.path.dirname(checkout.root),
            .available = checkout.availability == .present,
        } });
        for (checkout.sessions) |info| {
            try rows.append(self.allocator, sessionRow(info, current, checkout.availability == .present));
        }
        if (checkout.next) |next| try rows.append(self.allocator, .{ .older = .{
            .request = .{ .root = checkout.root, .before = next },
        } });
    }
    self.showRows(arena, rows, startup);
}

pub fn showLegacy(self: *Picker, sessions: []const Database.SessionInfo, current: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(Row) = try .initCapacity(self.allocator, sessions.len);
    errdefer rows.deinit(self.allocator);
    for (sessions) |info| rows.appendAssumeCapacity(.{ .session = .{
        .info = .{ .handle = try a.dupe(u8, info.public_id), .title = try a.dupe(u8, info.title), .live = info.live },
        .current = std.mem.eql(u8, info.public_id, current),
    } });
    self.showRows(arena, rows, false);
}

fn sessionRow(info: History.Session, current: []const u8, checkout_available: bool) Row {
    var session = info;
    session.available = checkout_available and info.available;
    return .{ .session = .{ .info = session, .current = std.mem.eql(u8, current, session.handle) } };
}

fn showRows(self: *Picker, arena: std.heap.ArenaAllocator, rows: std.ArrayList(Row), startup: bool) void {
    self.close();
    self.arena = arena;
    self.rows = rows;
    self.open = true;
    self.startup = startup;
    var first: ?usize = null;
    for (rows.items, 0..) |row, i| {
        if (row != .session or !row.selectable()) continue;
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
    const entry = self.focusedSession() orelse return null;
    return if (entry.available) entry else null;
}

fn focusedSession(self: *const Picker) ?History.Session {
    const i = self.selected orelse return null;
    const row = self.rows.items[i];
    return if (row == .session) row.session.info else null;
}

const HandoffLoad = struct { ticket: u64, request: Handoff.Request };

fn requestHandoff(self: *Picker, request: Handoff.Request) HandoffLoad {
    self.last_ticket += 1;
    self.preview_ticket = self.last_ticket;
    self.preview_open = true;
    return .{ .ticket = self.last_ticket, .request = request };
}

pub fn beginPreview(self: *Picker) ?HandoffLoad {
    const entry = self.focusedSession() orelse return null;
    self.closePreview();
    return self.requestHandoff(.{ .handle = entry.handle });
}

pub fn changePreview(self: *Picker, action: @FieldType(Handoff.Request, "action"), edited: []const u8) ?HandoffLoad {
    if (self.preview_ticket != null) return null;
    const current = self.preview orelse return null;
    return self.requestHandoff(.{ .handle = current.handle, .action = action, .edited = edited, .expected = current.revision });
}

pub fn applyPreview(self: *Picker, ticket: u64, arena: std.heap.ArenaAllocator, preview: ?Handoff.Preview) void {
    var owned = arena;
    if (self.preview_ticket != ticket or preview == null) {
        owned.deinit();
        if (self.preview_ticket == ticket) self.preview_ticket = null;
        return;
    }
    if (self.preview_arena) |*old| old.deinit();
    self.preview_arena = owned;
    self.preview = preview;
    self.preview_ticket = null;
}

pub fn closePreview(self: *Picker) void {
    if (self.preview_arena) |*arena| arena.deinit();
    self.preview_arena = null;
    self.preview = null;
    self.preview_open = false;
    self.preview_ticket = null;
    self.preview_scroll = 0;
    self.preview_max_scroll = 0;
    self.confirm_clear = false;
}

fn selectedOlder(self: *const Picker) ?Older {
    const i = self.selected orelse return null;
    const row = self.rows.items[i];
    return if (row == .older) row.older else null;
}

pub fn beginPage(self: *Picker) ?PageLoad {
    const older = self.selectedOlder() orelse return null;
    if (older.state == .loading) return null;
    self.last_ticket += 1;
    self.rows.items[self.selected.?].older.state = .{ .loading = self.last_ticket };
    return .{ .ticket = self.last_ticket, .request = older.request };
}

pub fn applyPage(self: *Picker, ticket: u64, reply: ?History.Page, current: []const u8) !void {
    const index = for (self.rows.items, 0..) |row, i| {
        if (row == .older and row.older.state == .loading and row.older.state.loading == ticket) break i;
    } else return;
    const older = &self.rows.items[index].older;
    older.state = .failed;
    const page = reply orelse return;
    if (!std.mem.eql(u8, page.root, older.request.root)) return;

    var first = index;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(self.allocator);
    while (self.rows.items[first - 1] == .session) {
        first -= 1;
        try seen.put(self.allocator, self.rows.items[first].session.info.handle, {});
    }
    const checkout = self.rows.items[first - 1].checkout;
    const a = self.arena.?.allocator();
    var added: std.ArrayList(Row) = .empty;
    defer added.deinit(self.allocator);
    for (page.sessions) |info| {
        const entry = try seen.getOrPut(self.allocator, info.handle);
        if (entry.found_existing) continue;
        var owned = info;
        owned.handle = try a.dupe(u8, info.handle);
        owned.title = try a.dupe(u8, info.title);
        owned.cwd = try a.dupe(u8, info.cwd);
        try added.append(self.allocator, sessionRow(owned, current, checkout.available));
    }
    const session_count = added.items.len;
    if (page.next) |next| {
        var cursor = next;
        cursor.public_id = try a.dupe(u8, next.public_id);
        try added.append(self.allocator, .{ .older = .{
            .request = .{ .root = older.request.root, .before = cursor },
        } });
    }
    try self.rows.replaceRange(self.allocator, index, 1, added.items);
    if (self.scroll > index or (self.scroll == index and (self.selected orelse index) > index)) {
        self.scroll = self.scroll - 1 + added.items.len;
    }
    if (self.selected) |i| {
        if (i > index) {
            self.selected = i - 1 + added.items.len;
        } else if (i == index) {
            self.selected = for (added.items[0..session_count], index..) |row, j| {
                if (row.selectable()) break j;
            } else if (session_count == 0 and page.next != null) index else null;
        }
    }
    self.clampScroll();
}

pub const Action = enum { none, cancel, choose, load_older, preview, edit_handoff, clear_handoff };

pub fn handleKey(self: *Picker, key: vaxis.Key) Action {
    if (self.preview_open) return self.previewKey(key);
    if (key.matches(vaxis.Key.escape, .{})) return .cancel;
    if (key.matches('h', .{}) and self.focusedSession() != null) return .preview;
    if (key.matches(vaxis.Key.enter, .{})) {
        if (self.selectedOlder()) |older| return if (older.state == .loading) .none else .load_older;
        return if (self.selectedSession() != null) .choose else .none;
    }
    if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) self.move(.up);
    if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) self.move(.down);
    if (key.matches(vaxis.Key.page_up, .{})) self.scrollPage(.up);
    if (key.matches(vaxis.Key.page_down, .{})) self.scrollPage(.down);
    return .none;
}

fn previewKey(self: *Picker, key: vaxis.Key) Action {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.closePreview();
    } else if (key.matches('c', .{}) and self.preview_ticket == null and self.preview != null and self.preview.?.revision != null) {
        if (self.confirm_clear) {
            self.confirm_clear = false;
            return .clear_handoff;
        }
        self.confirm_clear = true;
        return .none;
    } else if (key.matches('e', .{}) and self.preview_ticket == null and self.preview != null) {
        self.confirm_clear = false;
        return .edit_handoff;
    } else if (key.matches(vaxis.Key.up, .{}) or key.matches('k', .{})) {
        self.preview_scroll -|= 1;
    } else if (key.matches(vaxis.Key.down, .{}) or key.matches('j', .{})) {
        self.preview_scroll = @min(self.preview_scroll + 1, self.preview_max_scroll);
    }
    self.confirm_clear = false;
    return .none;
}

fn move(self: *Picker, direction: Direction) void {
    const next = switch (direction) {
        .down => blk: {
            const start = if (self.selected) |i| i + 1 else self.scroll;
            for (start..self.rows.items.len) |i| {
                if (self.rows.items[i].selectable()) break :blk i;
            }
            return;
        },
        .up => blk: {
            var i = self.selected orelse @min(self.scroll + self.visible, self.rows.items.len);
            while (i > 0) {
                i -= 1;
                if (self.rows.items[i].selectable()) break :blk i;
            }
            return;
        },
    };
    self.selected = next;
    self.clampScroll();
}

fn scrollPage(self: *Picker, direction: Direction) void {
    const step = @max(self.visible -| 1, 1);
    self.scroll = switch (direction) {
        .up => self.scroll -| step,
        .down => @min(self.scroll + step, self.rows.items.len -| self.visible),
    };
    if (self.selected) |i| {
        if (i < self.scroll or i >= self.scroll + self.visible) self.selected = null;
    }
}

fn clampScroll(self: *Picker) void {
    self.scroll = @min(self.scroll, self.rows.items.len -| self.visible);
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
    if (self.preview_open) return try self.drawPreview(ctx, parent, size);
    self.visible = @min(max_rows, size.height - 6);
    self.clampScroll();
    const rows = @min(self.rows.items.len, self.visible);
    const height: u16 = @intCast(@max(rows, 1) + 6);
    const width = @min(box_width, size.width - 4);
    const surface = try w.surfaceClamped(ctx.arena, parent, .{ .width = width, .height = height });
    w.fill(surface, theme.card.cell);

    _ = w.writeText(surface, pad, 1, clip("Projects and sessions", width - 2 * pad - 4), theme.on_card(theme.fg).bold().cell);
    w.writeTextRight(surface, 1, pad, "esc", theme.on_card(theme.fg_dim).cell);
    if (rows == 0) _ = w.writeText(surface, pad, 3, "nothing saved yet", theme.on_card(theme.fg_dim).cell);

    for (self.rows.items[self.scroll..][0..rows], self.scroll..) |entry, i| {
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
            .older => |older| {
                const label = switch (older.state) {
                    .ready => "Load older sessions",
                    .loading => "Loading older sessions…",
                    .failed => "Retry loading older sessions",
                };
                _ = w.writeText(surface, pad + 4, row, clip(label, width - 2 * pad - 4), base.withFg(if (older.state == .loading) theme.fg_dim else theme.accent_alt).cell);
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

    const hint: []const u8 = if (self.selectedOlder()) |older|
        if (older.state == .loading) "PgUp/Dn scroll   ↑↓ select" else "↑↓ select   enter load   PgUp/Dn scroll"
    else if (self.selectedSession() != null)
        "h handoff   enter open   ↑↓ select   PgUp/Dn scroll"
    else if (self.focusedSession() != null)
        "h handoff   ↑↓ select   PgUp/Dn scroll"
    else
        "PgUp/Dn scroll   ↑↓ select";
    _ = w.writeText(surface, pad, height - 2, clip(hint, width - 2 * pad), theme.on_card(theme.fg_dim).cell);
    return .{ .surface = surface, .origin = .{ .row = (size.height - height) / 2, .col = (size.width - width) / 2 } };
}

fn drawPreview(self: *Picker, ctx: vxfw.DrawContext, parent: vxfw.Widget, size: vxfw.Size) !Drawn {
    const height = @min(size.height - 2, 24);
    const width = @min(box_width, size.width - 4);
    const surface = try w.surfaceClamped(ctx.arena, parent, .{ .width = width, .height = height });
    w.fill(surface, theme.card.cell);
    const style = theme.on_card(theme.fg).cell;
    const dim = theme.on_card(theme.fg_dim).cell;
    _ = w.writeText(surface, pad, 1, "Session handoff", theme.on_card(theme.fg).bold().cell);
    w.writeTextRight(surface, 1, pad, "esc", dim);
    const text = if (self.preview) |p| p.text else if (self.preview_ticket != null) "Loading…" else "Could not load the handoff.";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var wrapped: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |line| {
        var left = line;
        while (true) {
            const part = clip(left, width - 2 * pad);
            try wrapped.append(ctx.arena, part);
            if (part.len == left.len or part.len == 0) break;
            left = left[part.len..];
        }
    }
    const visible = height - 4;
    self.preview_max_scroll = wrapped.items.len -| visible;
    self.preview_scroll = @min(self.preview_scroll, self.preview_max_scroll);
    for (wrapped.items[self.preview_scroll..][0..@min(visible, wrapped.items.len - self.preview_scroll)], 2..) |line, row| {
        _ = w.writeText(surface, pad, @intCast(row), line, style);
    }
    const hint = if (self.preview_ticket != null) "Working…" else if (self.confirm_clear) "Press c again to clear" else if (self.preview) |preview|
        (if (preview.revision == null) "e edit   ↑↓ scroll" else "e edit   c clear   ↑↓ scroll")
    else
        "esc back";
    _ = w.writeText(surface, pad, height - 2, clip(hint, width - 2 * pad), dim);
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
    try testing.expectEqual(@as(usize, 8), picker.rows.items.len);
    try testing.expectEqualStrings("[missing] topic", picker.rows.items[3].checkout.label);
    try testing.expectEqualStrings("ses_main", picker.selectedSession().?.handle);
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.down });
    try testing.expect(picker.selectedSession() == null);
    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    try testing.expectEqual(Action.preview, picker.handleKey(.{ .codepoint = 'h' }));
    try testing.expectEqualStrings("ses_topic", picker.beginPreview().?.request.handle);
    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.escape }));
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.down });
    try testing.expectEqualStrings("ses_other", picker.selectedSession().?.handle);
    try testing.expectEqual(Action.choose, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.up });
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.up });
    try testing.expectEqualStrings("ses_main", picker.selectedSession().?.handle);
}

test "the cursor clamps and the window follows it" {
    var picker = init(std.testing.allocator);
    const rows: [15]Row = @splat(.{ .session = .{ .current = false, .info = .{ .handle = "ses", .title = "" } } });
    defer picker.deinit();
    try picker.rows.appendSlice(picker.allocator, &rows);
    picker.selected = 0;
    picker.move(.up);
    try std.testing.expectEqual(@as(?usize, 0), picker.selected);
    for (0..12) |_| picker.move(.down);
    try std.testing.expectEqual(@as(?usize, 12), picker.selected);
    try std.testing.expectEqual(@as(usize, 12 - max_rows + 1), picker.scroll);
    for (0..99) |_| picker.move(.down);
    try std.testing.expectEqual(@as(?usize, 14), picker.selected);
}

test "paging keeps unavailable history previewable but not resumable" {
    const testing = std.testing;
    var picker = init(testing.allocator);
    var rows: [24]Row = @splat(.{ .session = .{ .current = false, .info = .{
        .handle = "ses_missing",
        .title = "",
        .available = false,
    } } });
    rows[0].session.info.available = true;
    defer picker.deinit();
    try picker.rows.appendSlice(picker.allocator, &rows);
    picker.selected = 0;
    _ = picker.handleKey(.{ .codepoint = vaxis.Key.page_down });
    try testing.expectEqual(max_rows - 1, picker.scroll);
    try testing.expect(picker.selectedSession() == null);
    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    picker.move(.down);
    try testing.expect(picker.selectedSession() == null);
    try testing.expectEqualStrings("ses_missing", picker.focusedSession().?.handle);
    try testing.expectEqual(Action.none, picker.handleKey(.{ .codepoint = vaxis.Key.enter }));
    try testing.expectEqual(Action.preview, picker.handleKey(.{ .codepoint = 'h' }));
    for (0..max_rows) |_| picker.move(.up);
    try testing.expectEqual(@as(?usize, 0), picker.selected);
    try testing.expectEqual(@as(usize, 0), picker.scroll);
}

test "loading older sessions inserts only new rows without moving a later selection" {
    const testing = std.testing;
    var picker = init(testing.allocator);
    defer picker.deinit();
    try picker.showProjects(.init(testing.allocator), .{ .checkouts = &.{
        .{
            .root = "/main",
            .repository_id = 1,
            .repository_name = "repo",
            .availability = .present,
            .sessions = &.{.{ .handle = "new", .title = "" }},
            .next = .{ .checkout_id = 1, .updated_at = 2, .public_id = "new", .row_id = 3 },
        },
        .{
            .root = "/other",
            .repository_id = 1,
            .repository_name = "repo",
            .availability = .present,
            .sessions = &.{.{ .handle = "other", .title = "" }},
        },
    } }, "new", false);
    picker.visible = 2;
    const enter: vaxis.Key = .{ .codepoint = vaxis.Key.enter };
    picker.move(.down);
    try testing.expectEqual(Action.load_older, picker.handleKey(enter));
    const load = picker.beginPage().?;
    try testing.expectEqualStrings("/main", load.request.root);
    try testing.expectEqual(Action.none, picker.handleKey(enter));
    try testing.expect(picker.beginPage() == null);
    picker.move(.down);
    const offset = picker.selected.? - picker.scroll;
    try picker.applyPage(load.ticket, .{ .root = "/main", .sessions = &.{
        .{ .handle = "new", .title = "duplicate" },
        .{ .handle = "older", .title = "older", .has_open_todos = true },
        .{ .handle = "older", .title = "duplicate" },
        .{ .handle = "oldest", .title = "oldest" },
    } }, "new");
    try testing.expectEqualStrings("other", picker.selectedSession().?.handle);
    try testing.expectEqual(offset, picker.selected.? - picker.scroll);
    try testing.expectEqual(@as(usize, 7), picker.rows.items.len);
    picker.move(.up);
    try testing.expectEqualStrings("oldest", picker.selectedSession().?.handle);
    picker.move(.up);
    try testing.expectEqualStrings("older", picker.selectedSession().?.handle);
    try testing.expect(picker.selectedSession().?.has_open_todos);
    picker.move(.up);
    try testing.expectEqualStrings("new", picker.selectedSession().?.handle);
}

test "a missing checkout can load older rows, retry and ignore a reply from a previous picker" {
    const testing = std.testing;
    const history: History = .{ .checkouts = &.{.{
        .root = "/missing",
        .repository_name = "repo",
        .availability = .missing,
        .sessions = &.{.{ .handle = "new", .title = "" }},
        .next = .{ .checkout_id = 1, .updated_at = 2, .public_id = "new", .row_id = 2 },
    }} };
    const continuation: History.Page = .{
        .root = "/missing",
        .sessions = &.{.{ .handle = "old", .title = "", .has_open_todos = true }},
        .next = .{ .checkout_id = 1, .updated_at = 1, .public_id = "old", .row_id = 1 },
    };
    var picker = init(testing.allocator);
    defer picker.deinit();
    try picker.showProjects(.init(testing.allocator), history, "", false);
    picker.move(.down);
    const stale = picker.beginPage().?;
    picker.close();
    try picker.showProjects(.init(testing.allocator), history, "", true);
    picker.move(.down);
    const failed = picker.beginPage().?;
    try picker.applyPage(stale.ticket, continuation, "");
    try testing.expectEqual(@as(usize, 4), picker.rows.items.len);
    try testing.expectEqual(failed.ticket, picker.selectedOlder().?.state.loading);
    try picker.applyPage(failed.ticket, null, "");
    try testing.expect(picker.selectedOlder().?.state == .failed);
    const retry = picker.beginPage().?;
    try testing.expectEqualDeep(failed.request, retry.request);
    try picker.applyPage(retry.ticket, continuation, "");
    try testing.expectEqual(@as(usize, 5), picker.rows.items.len);
    const row = picker.rows.items[3];
    try testing.expect(row.session.info.has_open_todos);
    try testing.expect(!row.session.info.available);
    try testing.expect(picker.selectedSession() == null);
    const preview = picker.beginPreview().?;
    try testing.expectEqualStrings("old", preview.request.handle);
    picker.closePreview();
    picker.applyPreview(preview.ticket, .init(testing.allocator), .{ .handle = "old", .text = "stale", .editable = "{}", .revision = null });
    try testing.expect(picker.preview == null);
    picker.move(.down);
    const last = picker.beginPage().?;
    try testing.expectEqualStrings("old", last.request.before.public_id);
    try picker.applyPage(last.ticket, .{ .root = "/missing", .sessions = &.{} }, "");
    try testing.expectEqual(@as(usize, 4), picker.rows.items.len);
    try testing.expect(picker.selectedOlder() == null);
    try testing.expect(picker.startup);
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
        defer picker.deinit();
        try picker.rows.appendSlice(picker.allocator, rows[0..count]);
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
