//! Keys and mouse: which input does what.
//!
//! Everything here reads an event and calls a verb - on the Model for state, on
//! `commands` for the app's commands. Routing is where every feature meets, so
//! it lives apart from the state it drives rather than in the middle of it.

const builtin = @import("builtin");
const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const agents = @import("../agent/agent.zig");
const commands = @import("commands.zig");
const bell = @import("bell.zig");
const Model = @import("model.zig");
const Selection = @import("selection.zig");
const transcript_map = @import("transcript_map.zig");
const render = @import("render.zig");
const widget_pool = @import("widget_pool.zig");
const themes = @import("themes.zig");

pub fn handleSubmit(ptr: ?*anyopaque, ctx: *vxfw.EventContext, value: []const u8) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr.?));
    if (value.len == 0) return;

    if (try commands.runCommand(self, ctx, value)) return;

    if (try commands.offerProvidersInstead(self)) {
        ctx.redraw = true;
        return;
    }

    if (self.mirror.state() == .awaiting_answer) {
        try self.mirror.answer(value);
        self.input.clear();
        self.scroll = 0;
        try self.scheduleTick(ctx);
        ctx.redraw = true;
        return;
    }

    if (try self.steerTurn(value)) {
        self.scroll = 0;
        ctx.redraw = true;
        return;
    }

    try self.startTurn(ctx, value);
}

pub fn typeErasedCaptureHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr));
    switch (event) {
        .mouse => |mouse| {
            if (try trackPlan(self, ctx, mouse)) return;
            try trackSelection(self, ctx, mouse);
        },
        else => {},
    }
}

/// Clicking the plan collapses or expands it, and hovering says that it can be.
///
/// Handled here rather than by a widget of its own because the sidebar is drawn
/// as one flat surface: there is nothing for vxfw to route a click to, and the
/// rows the plan occupied last frame are enough to find it.
///
/// Called from both mouse phases. Which one the root sees depends on what was
/// drawn under the pointer: over a widget it is an ancestor and captures, over
/// a plain region it is the target itself and its capture handler never runs.
/// Consuming a press in the capture phase is what stops the two from toggling
/// twice. Returns whether the event was the plan's.
fn trackPlan(self: *Model, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !bool {
    if (self.transcript_drag != null or self.selection.dragging) return false;

    const row: u16 = @intCast(@max(mouse.row, 0));
    const col: u16 = @intCast(@max(mouse.col, 0));

    const over = self.plan_bottom > self.plan_top and
        col >= self.sidebar_col and
        row >= self.plan_top and
        row < self.plan_bottom;

    if (over != self.plan_hover) {
        self.plan_hover = over;
        try ctx.setMouseShape(if (over) .pointer else .default);
        ctx.redraw = true;
    }
    if (!over) return false;

    switch (mouse.button) {
        .wheel_up, .wheel_down, .wheel_left, .wheel_right => return false,
        .left => {},
        else => return true,
    }
    if (mouse.type != .press) return true;

    self.mirror.todos.expanded = !self.mirror.todos.expanded;
    ctx.consumeAndRedraw();
    return true;
}

/// Mouse selection, driven from whichever phase reaches the root.
pub fn trackSelection(self: *Model, ctx: *vxfw.EventContext, mouse: vaxis.Mouse) !void {
    const point: Selection.Point = .{
        .row = @intCast(@max(mouse.row, 0)),
        .col = @intCast(@max(mouse.col, 0)),
    };
    if (self.transcript_drag != null) {
        if (mouse.type == .press and mouse.button == .left) return endTranscriptDrag(self, ctx);
        return dragTranscript(self, ctx, mouse, point);
    }
    if (mouse.button != .left) return;

    switch (mouse.type) {
        .press => {
            if (self.selection.isActive()) ctx.redraw = true;
            self.selection.clear();
            self.press_point = point;
        },
        .drag => {
            const start = self.press_point orelse point;
            if (!self.selection.dragging) {
                if (!self.selection.begin(start)) return;
                startTranscriptDrag(self, start, point);
            }
            self.selection.extend(point);
            if (self.transcript_drag != null) return dragTranscript(self, ctx, mouse, point);
            return ctx.consumeAndRedraw();
        },
        .release => {
            if (self.selection.dragging) {
                self.selection.end();
                try self.copySelection(ctx);
                self.selection.clear();
                return ctx.consumeAndRedraw();
            }
            if (self.press_point) |start| {
                if (start.row == point.row and start.col == point.col) openLink(self, point);
            }
        },
        else => {},
    }
}

/// Hold a drag that started in the transcript to the text under it, when the
/// transcript is what it started in.
fn startTranscriptDrag(self: *Model, start: Selection.Point, point: Selection.Point) void {
    const layout = self.transcriptLayout() orelse return;
    if (!std.meta.eql(self.selection.area, layout.area)) return;
    const anchor = layout.locate(start) orelse return;
    self.transcript_drag = .{ .anchor = anchor, .pointer = point, .start_row = start.row };
}

/// Every mouse event while a transcript drag is held: the drag owns the mouse
/// until it is let go, wherever the pointer goes. A motion with no button held
/// is a release the terminal never reported, from letting go outside it.
fn dragTranscript(self: *Model, ctx: *vxfw.EventContext, mouse: vaxis.Mouse, point: Selection.Point) !void {
    const drag = &self.transcript_drag.?;
    const area = (self.transcriptLayout() orelse return endTranscriptDrag(self, ctx)).area;

    if (mouse.type == .release or (mouse.type == .motion and mouse.button == .none)) {
        return endTranscriptDrag(self, ctx);
    }
    switch (mouse.button) {
        .wheel_up => {
            self.scrollBy(ctx, 3);
            try self.pageHistoryIfNeeded();
        },
        .wheel_down => self.scrollBy(ctx, -3),
        .left => {
            drag.pointer = point;
            if (point.row != drag.start_row) drag.left_start_row = true;
            const held = drag.left_start_row or point.row < area.top or point.row > area.bottom;
            drag.edge = if (held and point.row <= area.top)
                .top
            else if (held and point.row >= area.bottom)
                .bottom
            else
                .none;
            if (drag.edge != .none) try scheduleDragTick(self, ctx);
        },
        else => {},
    }
    ctx.consumeAndRedraw();
}

/// Let go of a transcript drag: copy what it covered, on screen or not. One
/// that never got past the cell next to where it started is a click that
/// wobbled, and is passed on for a card or link under it to take.
fn endTranscriptDrag(self: *Model, ctx: *vxfw.EventContext) !void {
    const drag = self.transcript_drag orelse return;
    self.transcript_drag = null;
    defer self.selection.clear();

    const layout = self.transcriptLayout() orelse return ctx.consumeAndRedraw();
    const head = layout.locate(drag.pointer) orelse return ctx.consumeAndRedraw();
    if (!drag.left_start_row and isWobble(drag.anchor, head)) {
        ctx.redraw = true;
        return;
    }
    defer ctx.consumeAndRedraw();
    const from, const to = if (drag.anchor.order(head) == .lt) .{ drag.anchor, head } else .{ head, drag.anchor };

    const copied = try render.transcriptText(self, self.allocator, from, to) orelse return;
    defer self.allocator.free(copied);
    if (copied.len == 0) return;
    try ctx.copyToClipboard(copied);
    try self.notification.show(ctx, .info, "Copied to clipboard");
}

fn isWobble(anchor: transcript_map.Position, head: transcript_map.Position) bool {
    if (anchor.block.order(head.block) != .eq or anchor.row != head.row) return false;
    return @max(anchor.col, head.col) - @min(anchor.col, head.col) <= 1;
}

/// How often a drag held at the transcript's edge scrolls it by a row.
const drag_scroll_ms = 50;

fn scheduleDragTick(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.drag_tick_pending) return;
    self.drag_tick_pending = true;
    try ctx.tick(drag_scroll_ms, dragTicker(self));
}

/// What edge-scroll ticks are sent to, apart from the spinner's, so the two
/// never run each other's work.
fn dragTicker(self: *Model) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = onDragTick, .drawFn = noDraw };
}

fn noDraw(_: *anyopaque, _: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
    unreachable;
}

fn onDragTick(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr));
    if (event != .tick) return;
    self.drag_tick_pending = false;
    const drag = self.transcript_drag orelse return;
    const before = self.scroll;
    switch (drag.edge) {
        .none => return,
        .top => {
            self.scrollBy(ctx, 1);
            try self.pageHistoryIfNeeded();
        },
        .bottom => self.scrollBy(ctx, -1),
    }
    const more_above = drag.edge == .top and self.shown().dropped > 0;
    if (self.scroll == before and !more_above) return;
    try scheduleDragTick(self, ctx);
    ctx.redraw = true;
}

/// Hand a clicked link to the desktop's opener.
pub fn openLink(self: *Model, point: Selection.Point) void {
    const uri = self.selection.linkAt(point.row, point.col) orelse return;
    openUrl(self, uri);
}

/// Hand a web address to the desktop's opener, in the background so a slow
/// browser launch never holds up the screen.
pub fn openUrl(self: *Model, uri: []const u8) void {
    if (builtin.is_test) return;
    if (!std.mem.startsWith(u8, uri, "http://") and !std.mem.startsWith(u8, uri, "https://")) return;

    const opener = switch (builtin.os.tag) {
        .macos => "open",
        .windows => return,
        else => "xdg-open",
    };

    const script = std.fmt.allocPrint(
        self.allocator,
        "{s} \"$1\" >/dev/null 2>&1 &",
        .{opener},
    ) catch return;
    defer self.allocator.free(script);

    const uri_z = self.allocator.dupe(u8, uri) catch return;
    defer self.allocator.free(uri_z);

    const result = std.process.run(self.allocator, self.io, .{
        .argv = &.{ "sh", "-c", script, "sh", uri_z },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return;
    self.allocator.free(result.stdout);
    self.allocator.free(result.stderr);
}

pub fn typeErasedEventHandler(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr));
    switch (event) {
        .init => {
            try self.scheduleTick(ctx);
            if (self.editor_notice) |notice| {
                self.editor_notice = null;
                try self.notification.show(ctx, .info, notice);
            }
        },
        .paste_start => {
            self.pasting = true;
            self.paste_buffer.clearRetainingCapacity();
            return ctx.consumeEvent();
        },
        .paste_end => {
            self.pasting = false;
            self.normalizePaste();
            try self.handlePaste(self.paste_buffer.items);
            self.paste_buffer.clearRetainingCapacity();
            try self.followDraft();
            return ctx.consumeAndRedraw();
        },
        .paste => |text| {
            defer self.allocator.free(text);
            try self.handlePaste(text);
            try self.followDraft();
            return ctx.consumeAndRedraw();
        },
        .mouse => |mouse| {
            if (try trackPlan(self, ctx, mouse)) return;
            try trackSelection(self, ctx, mouse);
            if (ctx.consume_event) return;

            if (mouse.button == .wheel_up) {
                self.scrollBy(ctx, 3);
                try self.pageHistoryIfNeeded();
                return ctx.consumeEvent();
            }
            if (mouse.button == .wheel_down) {
                self.scrollBy(ctx, -3);
                return ctx.consumeEvent();
            }
        },
        .focus_in => {
            self.focused = true;
            return;
        },
        .focus_out => {
            self.focused = false;
            return;
        },
        .tick => {
            self.retired_widgets.collect(self.allocator);
            self.tick_pending = false;
            try commands.followSignIn(self);
            const changes = try self.mirror.poll();
            if (self.mirror.takeModelsFailed()) {
                self.models.asking = 0;
                self.review_models_requested = false;
            }
            if (self.mirror.takeFailedDraft()) |draft| {
                defer self.allocator.free(draft);
                if (self.input.text.items.len == 0) {
                    try self.input.insertText(draft);
                    try self.followDraft();
                }
            }
            if (self.mirror.takeNotice()) |notice| {
                defer self.allocator.free(notice);
                try self.notification.show(ctx, .warn, notice);
            }
            if (self.mirror.takeSwitched()) try self.showReplacedTranscript();
            try self.followSubagent();
            while (self.mirror.takeAnswer()) |answer| try commands.showAnswer(self, ctx, answer);
            if (changes.directory) try self.refreshDirectory();
            if (changes.any) try commands.refreshMcpPicker(self);
            if (changes.transcript) {
                widget_pool.pruneWidgets(self);
                self.mentions.invalidate();
            }
            if (!self.mirror.isBusy()) self.quit_confirm.reset();
            ringIfFinished(self);
            reportStatus(self);
            if (self.mirror.isBusy()) {
                self.thinking.stream = self.mirror.thoughts();
                self.thinking.label = self.mirror.label();
                self.thinking.frame +%= 1;
            } else {
                self.thinking.stream = null;
            }
            // A server speaks whenever it likes, and vxfw has no way in but a tick.
            try self.scheduleTick(ctx);
            if (changes.grew and self.transcript_drag == null) self.scroll = 0;
            ctx.redraw = true;
        },
        .key_press => |key| {
            if (self.pasting) {
                if (key.text) |text| {
                    try self.paste_buffer.appendSlice(self.allocator, text);
                } else if (key.matches(vaxis.Key.enter, .{}) or
                    key.matches('j', .{ .ctrl = true }))
                {
                    try self.paste_buffer.append(self.allocator, '\n');
                } else if (key.matches(vaxis.Key.tab, .{})) {
                    try self.paste_buffer.append(self.allocator, '\t');
                }
                return ctx.consumeEvent();
            }

            if (self.sessions.open) {
                switch (self.sessions.handleKey(key)) {
                    .none => {},
                    .cancel => {
                        const startup = self.sessions.startup;
                        self.sessions.close();
                        if (startup) try commands.finishStartup(self);
                    },
                    .choose => {
                        if (self.sessions.selectedSession()) |chosen| try self.switchSession(chosen);
                        self.sessions.close();
                    },
                    .preview => if (self.sessions.beginPreview()) |request| {
                        self.mirror.sessionHandoff(request.ticket, request.request) catch |err| {
                            self.sessions.preview_ticket = null;
                            if (err == error.OutOfMemory) return err;
                        };
                    },
                    .edit_handoff => if (self.app != null) {
                        self.edit_requested = true;
                        ctx.quit = true;
                    },
                    .clear_handoff => if (self.sessions.changePreview(.clear, "")) |request| {
                        self.mirror.sessionHandoff(request.ticket, request.request) catch |err| {
                            self.sessions.preview_ticket = null;
                            if (err == error.OutOfMemory) return err;
                            try self.notification.show(ctx, .info, "Could not clear the handoff");
                        };
                    },
                    .load_older => if (self.sessions.beginPage()) |request| {
                        self.mirror.loadProjectPage(request.ticket, request.request) catch |err| {
                            if (err == error.OutOfMemory) return err;
                            try self.sessions.applyPage(request.ticket, null, self.mirror.status.handle);
                        };
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (self.rewind_picker.isOpen()) {
                switch (self.rewind_picker.handleKey(key)) {
                    .none => {},
                    .cancel => self.rewind_picker.close(),
                    .preview => |seq| try self.mirror.rewind(seq, null),
                    .rewind => |selected| try self.mirror.rewind(selected.seq, selected.choice),
                }
                return ctx.consumeAndRedraw();
            }

            if (self.permission_picker.isOpen()) {
                switch (try self.permission_picker.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.permission_picker.close(),
                    .remove => |allowance| try self.mirror.setApprovals(&.{allowance}, &.{}),
                    .add => |allowance| try self.mirror.setApprovals(&.{}, &.{allowance}),
                    .amend => |change| try self.mirror.setApprovals(&.{change.old}, &.{change.new}),
                }
                return ctx.consumeAndRedraw();
            }

            if (self.mcp_picker.isOpen()) {
                switch (try self.mcp_picker.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.mcp_picker.close(),
                    .toggle => try commands.toggleMcpServer(self, ctx),
                }
                return ctx.consumeAndRedraw();
            }

            if (self.effort_picker.open) {
                switch (self.effort_picker.handleKey(key)) {
                    .none => {},
                    .cancel => self.effort_picker.close(),
                    .choose => {
                        if (self.effort_picker.selected()) |level| try commands.setEffort(self, ctx, level);
                        self.effort_picker.close();
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (self.review_picker.open) {
                switch (self.review_picker.handleKey(key)) {
                    .none => {},
                    .cancel => self.review_picker.close(),
                    .choose => {
                        if (self.review_picker.selected()) |model| try commands.setReviewModel(self, ctx, model);
                        self.review_picker.close();
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (self.theme_picker.open) {
                switch (try self.theme_picker.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.theme_picker.close(),
                    .choose => {
                        if (self.theme_picker.selected()) |entry| commands.keepTheme(self, entry.id);
                        self.theme_picker.close();
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (self.connect.isOpen()) {
                switch (try self.connect.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.connect.close(),
                    .connect => |result| {
                        if (try commands.connectProvider(self, result)) {
                            self.connect.close();
                        } else {
                            try self.scheduleTick(ctx);
                        }
                    },
                    .cancel_sign_in => try commands.cancelSignIn(self),
                    .reopen_sign_in => commands.reopenSignIn(self),
                    .copy_sign_in => try commands.copySignInLink(self, ctx),
                }
                return ctx.consumeAndRedraw();
            }

            if (self.models.open) {
                switch (try self.models.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.models.close(),
                    .choose => {
                        defer self.models.close();
                        if (try commands.refuseMidTurn(self, ctx)) return ctx.consumeAndRedraw();
                        const entry = self.models.selected() orelse return ctx.consumeAndRedraw();
                        try commands.switchTo(self, entry);
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (self.rename.open) {
                switch (try self.rename.handleKey(ctx, key)) {
                    .none => {},
                    .cancel => self.rename.close(),
                    .submit => {
                        self.mirror.rename(self.rename.value()) catch {};
                        self.rename.close();
                    },
                }
                return ctx.consumeAndRedraw();
            }

            if (key.matches('c', .{ .ctrl = true })) {
                return self.handleInterrupt(ctx);
            }

            if (key.matches('r', .{ .ctrl = true })) {
                try self.rename.show(self.mirror.title());
                return ctx.consumeAndRedraw();
            }

            if (key.matches(vaxis.Key.tab, .{})) {
                try commands.switchAgent(self, ctx, agents.next(self.mirror.agentId()).id);
                return ctx.consumeAndRedraw();
            }

            // Not ctrl+m: in the legacy encoding that is carriage return.
            if (key.matches('o', .{ .ctrl = true })) {
                if (!try commands.refuseMidTurn(self, ctx)) try commands.showModels(self);
                return ctx.consumeAndRedraw();
            }

            if (key.matches('s', .{ .ctrl = true })) {
                try commands.showSessions(self);
                return ctx.consumeAndRedraw();
            }

            if (key.matches('p', .{ .ctrl = true })) {
                try commands.showProviders(self);
                return ctx.consumeAndRedraw();
            }

            if (key.matches('v', .{ .ctrl = true })) {
                self.attachClipboardImage();
                try self.followDraft();
                return ctx.consumeAndRedraw();
            }

            if (key.matches('t', .{ .ctrl = true })) {
                self.mirror.todos.expanded = !self.mirror.todos.expanded;
                return ctx.consumeAndRedraw();
            }
            if (key.matches('z', .{ .ctrl = true })) {
                suspendToShell(self);
                return ctx.consumeAndRedraw();
            }

            if (key.matches('e', .{ .ctrl = true })) {
                if (!self.mirror.isBusy() and self.app != null) {
                    self.edit_requested = true;
                    ctx.quit = true;
                }
                return ctx.consumeEvent();
            }

            if (key.matches('b', .{ .ctrl = true })) {
                if (self.inSubagent()) {
                    self.closeSubagent();
                    widget_pool.pruneWidgets(self);
                } else {
                    self.sidebar_open = !self.sidebar_open;
                }
                return ctx.consumeAndRedraw();
            }

            if (key.matches(vaxis.Key.page_up, .{})) {
                self.scrollBy(ctx, Model.page_scroll_rows);
                try self.pageHistoryIfNeeded();
                return ctx.consumeEvent();
            }
            if (key.matches(vaxis.Key.page_down, .{})) {
                self.scrollBy(ctx, -Model.page_scroll_rows);
                return ctx.consumeEvent();
            }

            if (key.matches(vaxis.Key.escape, .{}) and self.selection.isActive()) {
                self.selection.clear();
                return ctx.consumeAndRedraw();
            }

            if (self.mirror.state() == .awaiting_approval) {
                if (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.tab, .{ .shift = true })) {
                    self.approval.move(-1);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.right, .{}) or key.matches(vaxis.Key.tab, .{})) {
                    self.approval.move(1);
                    return ctx.consumeAndRedraw();
                }
                const proposals = self.mirror.status.pending_proposals;
                if (self.approval.selected == .always and (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{}))) {
                    self.approval.widen(if (key.matches(vaxis.Key.up, .{})) 1 else -1, proposals);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.enter, .{})) {
                    try self.mirror.decide(switch (self.approval.selected) {
                        .once => .once,
                        .always => .{ .always = if (self.approval.proposal(proposals)) |chosen| chosen.breadth else .subcommand },
                        .reject => .deny,
                    });
                    return self.afterDecision(ctx);
                }
                if (key.matches(vaxis.Key.escape, .{})) {
                    try self.mirror.decide(.deny);
                    return self.afterDecision(ctx);
                }
                return ctx.consumeEvent();
            }

            if (self.slash.isOpen()) {
                if (key.matches(vaxis.Key.escape, .{})) {
                    self.slash.close();
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.up, .{})) {
                    self.slash.moveSelection(-1);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.down, .{})) {
                    self.slash.moveSelection(1);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.tab, .{})) {
                    try self.acceptCommand();
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.enter, .{})) {
                    const is_run_on_enter = self.slash.runsOnEnter();
                    try self.acceptCommand();
                    if (is_run_on_enter) {
                        const line = try self.allocator.dupe(u8, self.input.text.items);
                        defer self.allocator.free(line);
                        self.input.clear();
                        _ = try commands.runCommand(self, ctx, line);
                    }
                    return ctx.consumeAndRedraw();
                }
            }

            if (self.mentions.isOpen()) {
                if (key.matches(vaxis.Key.escape, .{})) {
                    self.mentions.close();
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.up, .{})) {
                    self.mentions.moveSelection(-1);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.down, .{})) {
                    self.mentions.moveSelection(1);
                    return ctx.consumeAndRedraw();
                }
                if (key.matches(vaxis.Key.tab, .{}) or key.matches(vaxis.Key.enter, .{})) {
                    try self.acceptMention();
                    return ctx.consumeAndRedraw();
                }
            }

            if (key.matches(vaxis.Key.escape, .{}) and
                self.mirror.isBusy() and
                self.mirror.state() != .awaiting_approval)
            {
                try self.mirror.cancel();
                self.thinking.stream = null;
                try self.scheduleTick(ctx);
                return ctx.consumeAndRedraw();
            }

            if (key.matches(vaxis.Key.up, .{})) {
                if (try self.recall(.back)) {
                    try self.followDraft();
                    return ctx.consumeAndRedraw();
                }
            }
            if (key.matches(vaxis.Key.down, .{})) {
                if (try self.recall(.forward)) {
                    try self.followDraft();
                    return ctx.consumeAndRedraw();
                }
            }

            if (self.selection.isActive() and key.text != null) {
                self.selection.clear();
                ctx.redraw = true;
            }

            _ = try self.input.handleEvent(ctx, event);
            try self.followDraft();
            if (ctx.consume_event) return;
        },
        else => {},
    }
}

/// Say so once, for each turn that reaches the end of the loop.
fn ringIfFinished(self: *Model) void {
    if (self.mirror.finishedTurns() == self.rung_for) return;
    self.rung_for = self.mirror.finishedTurns();

    if (!bell.shouldRing(self.bell, self.focused)) return;
    const app = self.app orelse return;

    const said = if (self.mirror.outcome()) |outcome| outcome.label() else "done";
    bell.ring(app, self.environ, said);
}

/// Tell the terminal when what the session is doing changes. Unlike the bell,
/// focus does not matter: the terminal decides what a report shows.
fn reportStatus(self: *Model) void {
    const now = self.currentStatus();
    if (now.eql(self.reported)) return;
    self.reported = now;
    const app = self.app orelse return;
    bell.report(app, self.environ, now);
}

/// Hand the terminal back and stop the process, the way ctrl+z does for any
/// other program.
pub fn suspendToShell(self: *Model) void {
    if (builtin.os.tag == .windows or builtin.is_test) return;
    const app = self.app orelse return;
    const writer = app.tty.writer();

    const in_band_resize = app.vx.state.in_band_resize;

    app.vx.resetState(writer) catch {};
    std.posix.tcsetattr(app.tty.fd.handle, .FLUSH, app.tty.termios) catch {};

    std.posix.raise(std.posix.SIG.TSTP) catch {};

    _ = vaxis.Tty.makeRaw(app.tty.fd.handle) catch {};
    app.vx.enterAltScreen(writer) catch {};
    app.vx.enableDetectedFeatures(writer) catch {};
    app.vx.setMouseMode(writer, true) catch {};
    app.vx.setBracketedPaste(writer, true) catch {};
    app.vx.subscribeToColorSchemeUpdates(writer) catch {};
    writer.writeAll(bell.focus_set) catch {};
    if (in_band_resize) {
        writer.writeAll(vaxis.ctlseqs.in_band_resize_set) catch {};
        app.vx.state.in_band_resize = true;
    }
    writer.flush() catch {};

    app.vx.queueRefresh();
}
