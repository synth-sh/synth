//! What a slash command does, and the provider and model switching behind it.
//!
//! Split from the Model because these are the app's verbs: each one takes the
//! Model, changes something, and returns. The event router picks which; nothing
//! here knows about keys.

const std = @import("std");

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const agents = @import("../agent/agent.zig");
const Config = @import("../core/config.zig");
const mention = @import("../core/mention.zig");
const skill = @import("../core/skill.zig");
const catalog = @import("../provider/catalog.zig");
const Connect = @import("connect.zig");
const chatgpt_auth = @import("../provider/chatgpt_auth.zig");
const keys = @import("keys.zig");
const Database = @import("../core/database.zig");
const Mirror = @import("../acp/mirror.zig");
const synth = @import("../acp/synth.zig");
const client = @import("../acp/connection.zig");
const Model = @import("model.zig");
const ModelPicker = @import("model_picker.zig");
const Notification = @import("notification.zig");
const Slash = @import("slash.zig");
const SlashCommand = @import("../core/slash_command.zig");

/// Most transcript hits `/search` will show at once.
const search_limit: usize = 20;
const theme = @import("theme.zig");
const themes = @import("themes.zig");
const humanize = @import("../core/humanize.zig");

pub fn runCommand(self: *Model, ctx: *vxfw.EventContext, value: []const u8) !bool {
    const line = std.mem.trim(u8, value, SlashCommand.whitespace);
    if (line.len == 0 or line[0] != '/') return false;
    self.slash.close();

    if (std.mem.eql(u8, line, "/help")) {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const text = try Slash.helpText(arena_state.allocator(), self.skillsOffered());
        _ = try self.conversation.append(.{ .role = .assistant, .text = text });
        self.scroll = 0;
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/memory")) {
        try projectMemory(self, ctx, std.mem.trim(u8, line["/memory".len..], SlashCommand.whitespace));
        return true;
    }
    if (isCommand(line, "/remember")) {
        const text = std.mem.trim(u8, line["/remember".len..], SlashCommand.whitespace);
        if (text.len == 0) {
            try self.notification.show(ctx, .info, "Use /remember <note>");
        } else {
            try self.mirror.projectMemory(.add, null, text);
        }
        return true;
    }
    if (isCommand(line, "/search")) {
        try searchTranscripts(self, ctx, std.mem.trim(u8, line["/search".len..], " "));
        return true;
    }
    if (std.mem.eql(u8, line, "/prune")) {
        try pruneNow(self, ctx);
        return true;
    }
    const cd = "/" ++ SlashCommand.cd;
    if (isCommand(line, cd)) {
        if (self.mirror.isBusy()) return refuseCommand(self, ctx, line);
        const path = std.mem.trim(u8, line[cd.len..], " ");
        if (path.len == 0) {
            try self.notification.showFmt(ctx, .info, "{s}", .{self.mirror.status.cwd});
        } else try self.mirror.changeDirectory(path);
        return true;
    }
    const add_dir = "/" ++ SlashCommand.add_dir;
    if (isCommand(line, add_dir)) {
        if (self.mirror.isBusy()) return refuseCommand(self, ctx, line);
        try self.mirror.addDirectory(std.mem.trim(u8, line[add_dir.len..], " "));
        return true;
    }
    if (std.mem.eql(u8, line, "/" ++ SlashCommand.compact)) {
        if (try offerProvidersInstead(self)) return true;
        if (self.mirror.isBusy()) return refuseCommand(self, ctx, line);
        try self.startCompaction(ctx);
        return true;
    }
    if (std.mem.eql(u8, line, "/clear")) {
        if (!try self.clearSession()) return refuseCommand(self, ctx, line);
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/detach")) {
        self.mirror.detach() catch {};
        return true;
    }
    if (std.mem.eql(u8, line, "/sessions")) {
        try showSessions(self);
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/agent")) {
        const name = std.mem.trim(u8, line["/agent".len..], " ");
        if (name.len > 0) {
            try switchAgent(self, ctx, agents.findOrDefault(name).id);
        } else {
            try switchAgent(self, ctx, agents.next(self.mirror.agentId()).id);
        }
        return true;
    }
    if (isCommand(line, "/theme")) {
        const name = std.mem.trim(u8, line["/theme".len..], " ");
        if (name.len > 0) {
            keepTheme(self, themes.findOrDefault(name).id);
        } else {
            try self.theme_picker.show(themeId(self));
        }
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/approvals")) {
        const name = std.mem.trim(u8, line["/approvals".len..], " ");
        if (name.len == 0) {
            try self.notification.showFmt(ctx, .info, "Approvals: {s}. /approvals ask, auto or all to change", .{@tagName(self.mirror.status.approval_mode)});
        } else if (std.meta.stringToEnum(Config.Approvals, name)) |mode| {
            try self.mirror.setApprovalMode(mode);
            try self.notification.showFmt(ctx, .info, "{s}", .{approvalsSaying(mode)});
        } else {
            try self.notification.showFmt(ctx, .warn, "No approvals mode {s}: use ask, auto or all", .{name});
        }
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/rewind")) {
        self.rewind_picker.requested = true;
        try self.mirror.listCheckpoints();
        return true;
    }
    const hooks = "/" ++ SlashCommand.hooks;
    if (std.mem.eql(u8, line, hooks) or std.mem.startsWith(u8, line, hooks ++ " ")) {
        const command = @import("../core/hook_store.zig").parseCommand(line) catch {
            try self.notification.show(ctx, .warn, "Use /hooks list, review, trust, revoke, enable or disable [id]");
            return true;
        };
        try self.mirror.hooks(command.action, command.id);
        return true;
    }
    if (std.mem.eql(u8, line, "/permissions")) {
        self.permission_picker.requested = true;
        try self.mirror.listApprovals();
        return true;
    }
    if (std.mem.eql(u8, line, "/mcp")) {
        if (self.mirror.status.mcp.len > 0) {
            try self.mcp_picker.show(self.mirror.status.mcp);
        } else {
            try self.notification.show(ctx, .info, "No MCP servers configured");
        }
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/skills")) {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();

        const text = try skill.describe(arena_state.allocator(), self.mirror.skills, self.mirror.skill_paths);
        _ = try self.conversation.append(.{ .role = .assistant, .text = text });
        self.scroll = 0;
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/logout")) {
        try signOutOfChatGPT(self);
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/review-model")) {
        try chooseReviewModel(self, ctx, std.mem.trim(u8, line["/review-model".len..], " "));
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/effort")) {
        try chooseEffort(self, ctx, std.mem.trim(u8, line["/effort".len..], " "));
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/usage")) {
        try openUsage(self);
        ctx.redraw = true;
        return true;
    }
    if (std.mem.eql(u8, line, "/providers")) {
        try showProviders(self);
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/model")) {
        if (try offerProvidersInstead(self)) return true;
        if (self.mirror.isBusy()) return refuseCommand(self, ctx, line);
        const name = std.mem.trim(u8, line["/model".len..], " ");
        if (name.len > 0) {
            try self.mirror.switchTypedModel(name);
        } else {
            try showModels(self);
        }
        ctx.redraw = true;
        return true;
    }
    if (isCommand(line, "/rename")) {
        const name = std.mem.trim(u8, line["/rename".len..], " ");
        if (name.len > 0) {
            self.mirror.rename(name) catch {};
        } else {
            try self.rename.show(self.mirror.title());
        }
        ctx.redraw = true;
        return true;
    }
    return runSkill(self, ctx, line);
}

/// Invoke one of the server's skills by name: `/release 2.1`.
///
/// The server sends the instructions as an attachment rather than as the
/// message text, so the transcript shows what was typed and the model still
/// receives the whole skill: the same path an `@path` mention takes, which is
/// what keeps a two hundred line skill out of the conversation view.
fn runSkill(self: *Model, ctx: *vxfw.EventContext, line: []const u8) !bool {
    if (skill.findIn(self.skillsOffered(), skill.idOf(line)) == null) return false;

    if (self.mirror.isBusy()) {
        return refuseCommand(self, ctx, line);
    }
    if (try offerProvidersInstead(self)) return true;
    try self.remember(line);
    try self.mirror.runSkill(line);
    try self.followTurn(ctx);
    return true;
}

pub fn showSessions(self: *Model) !void {
    try self.mirror.listProjects(false);
}

fn approvalsSaying(mode: Config.Approvals) []const u8 {
    return switch (mode) {
        .ask => "Calls that need it ask you again",
        .auto => "Auto mode: the model judges calls, and blocks the risky ones",
        .all => "Every call runs without asking, outside the project too",
    };
}

fn projectMemory(self: *Model, ctx: *vxfw.EventContext, args: []const u8) !void {
    if (args.len == 0) return self.mirror.projectMemory(.list, null, "");
    var words = std.mem.tokenizeAny(u8, args, SlashCommand.whitespace);
    const action = words.next().?;
    if (words.next()) |raw| if (std.fmt.parseInt(i64, raw, 10) catch null) |id| {
        const text = std.mem.trim(u8, words.rest(), SlashCommand.whitespace);
        if (std.mem.eql(u8, action, "edit") and text.len != 0) return self.mirror.projectMemory(.edit, id, text);
        if ((std.mem.eql(u8, action, "forget") or std.mem.eql(u8, action, "undo")) and text.len == 0)
            return self.mirror.projectMemory(.forget, id, "");
    };
    try self.notification.show(ctx, .info, "Use /memory, /memory edit <id> <note>, or /memory forget <id>");
}

/// Show what the session's server answered.
pub fn showAnswer(self: *Model, ctx: *vxfw.EventContext, answer: Mirror.Answer) !void {
    switch (answer) {
        .sessions => |listed| {
            defer answer.deinit(self.allocator);
            try self.sessions.showLegacy(listed, self.mirror.status.handle);
        },
        .projects => |listed| {
            if (listed.startup) {
                for (listed.history.checkouts) |checkout| {
                    if (checkout.sessions.len > 0) break;
                } else {
                    defer answer.deinit(self.allocator);
                    return finishStartup(self);
                }
            }
            try self.sessions.showProjects(listed.arena, listed.history, self.mirror.status.handle, listed.startup);
        },
        .project_page => |reply| {
            defer answer.deinit(self.allocator);
            try self.sessions.applyPage(reply.ticket, if (reply.data) |data| data.page else null, self.mirror.status.handle);
        },
        .handoff => |reply| {
            self.sessions.applyPreview(reply.ticket, reply.arena, reply.preview);
            ctx.redraw = true;
        },
        .session_switch => |result| try self.finishSessionSwitch(result.switched, result.startup),
        .memory => |text| {
            defer answer.deinit(self.allocator);
            _ = try self.conversation.append(.{ .role = .assistant, .text = text });
            self.scroll = 0;
            ctx.redraw = true;
        },
        .search => |found| {
            defer answer.deinit(self.allocator);
            try showHits(self, ctx, found.query, found.hits);
        },
        .files => |paths| {
            self.mentions.supply(self.io, paths);
            try self.refreshMentions();
            ctx.redraw = true;
        },
        .models => |offer| {
            defer answer.deinit(self.allocator);
            var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena_state.deinit();
            const entries = try arena_state.allocator().alloc(ModelPicker.Entry, offer.models.offered.len);
            for (offer.models.offered, entries) |offered, *entry| entry.* = .{
                .name = offered.name,
                .provider = if (offered.provider.len > 0) offered.provider else self.mirror.status.provider,
                .provider_id = offered.provider_id,
                .efforts = offered.efforts,
                .effort = offered.effort,
            };
            try self.models.refill(entries, offer.models.recent);
            self.models.asking = offer.models.pending;
            try offerReviewModels(self, offer.models);
            ctx.redraw = true;
        },
        .subagent => |transcript| try self.receiveSubagent(transcript.seq, transcript.call, transcript.live, transcript.messages),
        .checkpoints => |listed| {
            defer answer.deinit(self.allocator);
            if (!self.rewind_picker.requested) return;
            if (listed.turns.len == 0) {
                self.rewind_picker.requested = false;
                try self.notification.show(ctx, .info, "No saved prompts to rewind");
            } else {
                try self.rewind_picker.show(listed.turns);
            }
            ctx.redraw = true;
        },
        .rewound => |rewound| {
            defer answer.deinit(self.allocator);
            if (rewound.applied) {
                self.rewind_picker.close();
                if (rewound.result.prompt) |prompt| {
                    self.input.clear();
                    self.held.clear();
                    try self.input.insertText(prompt);
                    try self.followDraft();
                }
            } else {
                try self.rewind_picker.preview(rewound.seq, rewound.result);
            }
            ctx.redraw = true;
        },
        .hooks => |text| {
            defer answer.deinit(self.allocator);
            _ = try self.conversation.append(.{ .role = .assistant, .text = text });
            self.scroll = 0;
            ctx.redraw = true;
        },
        .approvals => |standing| {
            defer answer.deinit(self.allocator);
            try self.permission_picker.receive(standing.allowances);
            ctx.redraw = true;
        },
        .providers => |known| {
            defer answer.deinit(self.allocator);
            var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
            defer arena_state.deinit();
            const states = try arena_state.allocator().alloc(Connect.State, known.states.len);
            for (known.states, states) |state, *out| out.* = .{
                .id = state.id,
                .host = state.host,
                .connected = state.connected,
                .active = state.active,
            };
            try self.connect.show(states);
        },
        .detached => ctx.quit = true,
    }
}

/// The theme in use, by id. Read from the database, since that is where it is
/// kept; the default when there is none.
pub fn themeId(self: *Model) []const u8 {
    const db = self.db orelse return themes.default_id;
    var buffer: [64]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const stored = db.setting(fixed.allocator(), "theme") catch return themes.default_id;
    return themes.findOrDefault(stored).id;
}

/// Paint in a theme and remember it. A theme outlives the session, so it is
/// stored the way the provider is.
pub fn keepTheme(self: *Model, id: []const u8) void {
    const chosen = themes.apply(id);
    if (self.db) |db| db.setSetting("theme", chosen.id) catch {};
}

/// Search this project's transcripts. The hits arrive on a later tick, and
/// are written into the view then.
fn searchTranscripts(self: *Model, ctx: *vxfw.EventContext, query: []const u8) !void {
    if (query.len == 0) {
        try self.notification.show(ctx, .info, "Give /search something to look for");
        return;
    }
    try self.mirror.search(query, search_limit);
}

/// Write search hits into the view.
fn showHits(self: *Model, ctx: *vxfw.EventContext, query: []const u8, hits: []const Database.Hit) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    if (hits.len == 0) {
        try out.writer.print("Nothing matching `{s}`.", .{query});
    } else {
        try out.writer.print("{d} message(s) matching `{s}`:\n", .{ hits.len, query });
        for (hits) |hit| {
            const named = if (hit.title.len > 0) hit.title else hit.public_id;
            try out.writer.print("\n**{s}** ({s})\n{s}: {s}\n", .{
                named,
                hit.public_id,
                hit.role,
                hit.excerpt,
            });
        }
    }

    _ = try self.conversation.append(.{ .role = .assistant, .text = out.written() });
    self.scroll = 0;
    ctx.redraw = true;
}

/// Apply the configured policy now, and say what it took out.
fn pruneNow(self: *Model, ctx: *vxfw.EventContext) !void {
    const db = self.db orelse {
        try self.notification.show(ctx, .info, "No database to prune");
        return;
    };

    const policy = self.prune_policy;
    if (!policy.any()) {
        try self.notification.show(ctx, .info, "Pruning is switched off in config.json");
        return;
    }

    const dropped = db.prune(policy, db.nowMs()) catch {
        try self.notification.show(ctx, .warn, "Could not prune the database");
        return;
    };
    if (dropped.any()) db.vacuum() catch {};

    var buffer: [128]u8 = undefined;
    var size: [humanize.bytes_len]u8 = undefined;
    const text = if (dropped.any())
        try std.fmt.bufPrint(&buffer, "Freed {s}: {d} session(s), {d} stored result(s)", .{
            humanize.bytes(&size, dropped.bytes_freed),
            dropped.sessions_deleted,
            dropped.blobs_dropped,
        })
    else
        try std.fmt.bufPrint(&buffer, "Nothing old enough to prune", .{});

    try self.notification.show(ctx, .info, text);
    ctx.redraw = true;
}

/// Change mode and say so. The change is silent otherwise: the tool schema and
/// the prompt both move, and neither is visible from the transcript.
pub fn switchAgent(self: *Model, ctx: *vxfw.EventContext, id: []const u8) !void {
    try self.mirror.useAgent(id);
    ctx.redraw = true;
}

/// Ask for the providers the server knows. They arrive on a later tick, and
/// open the dialog then.
pub fn showProviders(self: *Model) !void {
    try self.mirror.listProviders();
}

/// Point the session at a provider. Returns false while a ChatGPT sign-in it
/// starts will be waiting, so the dialog stays up for it.
pub fn connectProvider(self: *Model, result: Connect.Result) !bool {
    try self.mirror.connectProvider(result.id, result.host, result.key);
    self.models.clear();
    return catalog.findOrDefault(result.id).key != .oauth or self.connect.isConnected(result.id);
}

fn isOverSsh(self: *Model) bool {
    const environ = self.environ orelse return false;
    return environ.get("SSH_CONNECTION") != null or environ.get("SSH_TTY") != null;
}

pub fn cancelSignIn(self: *Model) !void {
    try self.mirror.cancelSignIn();
}

pub fn reopenSignIn(self: *Model) void {
    keys.openUrl(self, signInUrl(self) orelse return);
}

/// OSC 52, so the link reaches the clipboard of the machine the terminal is
/// on, which over SSH is the one with the browser.
pub fn copySignInLink(self: *Model, ctx: *vxfw.EventContext) !void {
    try ctx.copyToClipboard(signInUrl(self) orelse return);
    try self.notification.show(ctx, .info, "Sign-in link copied");
}

fn signInUrl(self: *Model) ?[]const u8 {
    const sign_in = self.mirror.status.sign_in orelse return null;
    return if (sign_in.url.len > 0) sign_in.url else null;
}

/// Called each tick: show the server's sign-in while one waits on a browser,
/// and put the dialog away once it settles. The callback listens on the
/// server's machine, so from anywhere else it takes a forward.
pub fn followSignIn(self: *Model) !void {
    const sign_in = self.mirror.status.sign_in orelse {
        if (self.connect.isSigningIn()) self.connect.close();
        return;
    };
    if (self.connect.isSigningIn() and std.mem.eql(u8, self.connect.sign_in_url, sign_in.url) and
        std.mem.eql(u8, self.connect.sign_in_code, sign_in.user_code)) return;
    const elsewhere = !std.mem.eql(u8, self.mirror.host, client.here) or isOverSsh(self);
    try self.connect.showSignIn(sign_in.url, sign_in.port, elsewhere);
    try self.connect.setSignInCode(sign_in.user_code);
    if (sign_in.url.len > 0) keys.openUrl(self, sign_in.url);
}

/// Revoking is a network round trip, so the server does it off the session's
/// thread and says how it went.
fn signOutOfChatGPT(self: *Model) !void {
    try self.mirror.signOut();
    self.models.clear();
}

/// Open ChatGPT's usage page, where the plan's and synth's limits are set.
fn openUsage(self: *Model) !void {
    keys.openUrl(self, chatgpt_auth.usage_url);
    try note(self, "Manage your ChatGPT plan usage at {s}", .{chatgpt_auth.usage_url});
}

/// Say something in the transcript, in the harness's own voice.
pub fn note(self: *Model, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(self.allocator, fmt, args);
    defer self.allocator.free(text);
    _ = try self.conversation.append(.{ .role = .assistant, .text = text });
    self.scroll = 0;
}

/// Whether `line` is `command` alone or followed by an argument, so `/effortx`
/// is not read as `/effort x`.
fn isCommand(line: []const u8, command: []const u8) bool {
    const typed = line[0..Slash.commandWordEnd(line)];
    return std.mem.eql(u8, typed, command);
}

test "slash commands match the whole name" {
    try std.testing.expect(isCommand("/model gpt-5", "/model"));
    try std.testing.expect(!isCommand("/models", "/model"));
    try std.testing.expect(!isCommand("/approvalsx", "/approvals"));
}

/// Nothing usable answers the session: none was chosen, or the ChatGPT
/// sign-in in use has ended.
pub fn needsProvider(self: *Model) bool {
    return self.mirror.status.provider_missing;
}

pub fn finishStartup(self: *Model) !void {
    if (self.startup_model) |name| {
        try self.mirror.switchModel(name, null, null);
        self.startup_model = null;
    }
    _ = try offerProvidersInstead(self);
}

test "a failed startup model request keeps the requested model" {
    const testing = std.testing;
    var model: Model = undefined;
    try @import("test_model.zig").offline(&model);
    defer model.deinit();
    model.startup_model = "requested";

    try testing.expectError(error.SessionEnded, finishStartup(&model));
    try testing.expectEqualStrings("requested", model.startup_model.?);
}

/// Open the providers dialog when there is nothing to act on. Returns whether
/// it did, so the caller stops.
pub fn offerProvidersInstead(self: *Model) !bool {
    if (!needsProvider(self)) return false;
    try showProviders(self);
    return true;
}

/// Ask for the models the server's providers offer. They arrive on a later
/// tick, and open the switcher then.
pub fn showModels(self: *Model) !void {
    if (try offerProvidersInstead(self)) return;
    if (!self.mirror.status.switchable) return;
    try self.models.reopen(self.mirror.status.model);
    try self.mirror.listModels(ModelPicker.max_recent);
}

pub fn refuseMidTurn(self: *Model, ctx: *vxfw.EventContext) !bool {
    if (!self.mirror.isBusy()) return false;
    try self.notification.show(ctx, .info, "Finish the turn first");
    return true;
}

fn refuseCommand(self: *Model, ctx: *vxfw.EventContext, line: []const u8) !bool {
    if (self.input.text.items.len == 0) {
        try self.input.insertText(line);
        try self.followDraft();
    }
    try self.notification.show(ctx, .info, "Finish the turn first");
    ctx.redraw = true;
    return true;
}

/// `/effort` alone opens the picker; with a level, sets it. Answers in a
/// toast: a note would join the conversation the model is sent.
fn chooseEffort(self: *Model, ctx: *vxfw.EventContext, level: []const u8) !void {
    if (try offerProvidersInstead(self)) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const provider = self.mirror.provider;
    const efforts = provider.effortsFor(provider.model);
    if (efforts.levels.len == 0) {
        return self.notification.show(ctx, .info, try std.fmt.allocPrint(arena, "{s} has no effort setting", .{provider.model}));
    }
    if (level.len == 0) return self.effort_picker.show("Effort", provider.model, efforts.levels, provider.effort);

    const is_offered = for (efforts.levels) |candidate| {
        if (std.mem.eql(u8, candidate, level)) break true;
    } else false;
    if (!is_offered) {
        const offered = try std.mem.join(arena, ", ", efforts.levels);
        return self.notification.show(ctx, .warn, try std.fmt.allocPrint(arena, "{s} offers: {s}", .{ provider.model, offered }));
    }
    try setEffort(self, ctx, level);
}

/// Refused mid-turn: the request in flight reads the level as it is built.
pub fn setEffort(self: *Model, ctx: *vxfw.EventContext, level: []const u8) !void {
    if (self.mirror.isBusy()) return self.notification.show(ctx, .info, "Finish the turn first");
    try self.mirror.setEffort(level);

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const said = try std.fmt.allocPrint(arena_state.allocator(), "{s} now runs at {s} effort", .{ self.mirror.provider.model, level });
    try self.notification.show(ctx, .info, said);
}

/// The row in the review model picker that goes back to the configured model.
const configured_review_model = "default";

/// `/review-model` alone lists the provider's models to pick from; with a
/// name, judges on that one.
fn chooseReviewModel(self: *Model, ctx: *vxfw.EventContext, name: []const u8) !void {
    if (try offerProvidersInstead(self)) return;
    if (name.len > 0) return setReviewModel(self, ctx, name);
    if (!self.mirror.status.switchable) {
        return self.notification.showFmt(ctx, .info, "{s} offers no other model to judge calls on", .{self.mirror.status.provider});
    }
    self.review_models_requested = true;
    try self.mirror.listModels(0);
}

/// Open the review model picker on the agent's provider's models once
/// `/review-model` has asked for them, and keep it current while it is open.
fn offerReviewModels(self: *Model, models: synth.Models) !void {
    if (!self.review_models_requested and !self.review_picker.open) return;
    self.review_models_requested = false;

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, configured_review_model);
    for (models.offered) |offered| {
        const is_other_provider = offered.provider_id.len > 0 and !std.mem.eql(u8, offered.provider_id, self.mirror.status.provider_id);
        if (!is_other_provider) try names.append(arena, offered.name);
    }
    const current = self.mirror.status.review_model;
    const highlighted = try arena.dupe(u8, self.review_picker.selected() orelse "");
    try self.review_picker.show("Review model", if (current.len > 0) current else self.mirror.status.model, names.items, if (current.len > 0) current else configured_review_model);
    self.review_picker.select(highlighted);
}

pub fn setReviewModel(self: *Model, ctx: *vxfw.EventContext, name: []const u8) !void {
    const is_configured = std.mem.eql(u8, name, configured_review_model);
    try self.mirror.setReviewModel(if (is_configured) "" else name);
    if (is_configured) return self.notification.show(ctx, .info, "Auto mode judges calls on the configured model");
    try self.notification.showFmt(ctx, .info, "Auto mode judges calls on {s}", .{name});
}

/// Switch to a model picked from the list, connecting its provider first when
/// it belongs to another one.
pub fn switchTo(self: *Model, entry: ModelPicker.Entry) !void {
    const provider_id = if (entry.provider_id.len > 0) entry.provider_id else null;
    try self.mirror.switchModel(entry.name, if (entry.effort_changed) entry.effort else null, provider_id);
}

pub fn toggleMcpServer(self: *Model, ctx: *vxfw.EventContext) !void {
    const chosen = self.mcp_picker.selected() orelse return;
    try self.mirror.toggleMcp(chosen.name);
    if (chosen.state != .off) {
        try self.notification.showFmt(ctx, .info, "{s} off", .{chosen.name});
    } else {
        try self.notification.showFmt(ctx, .info, "Connecting to {s}", .{chosen.name});
    }
    ctx.redraw = true;
}

/// Show the MCP servers as they stand now, if the picker is open.
pub fn refreshMcpPicker(self: *Model) !void {
    if (!self.mcp_picker.isOpen()) return;
    try self.mcp_picker.refresh(self.mirror.status.mcp);
}

test "the review picker opens for its own request, and a later listing only refreshes it" {
    const testing = std.testing;
    var model: Model = undefined;
    try @import("test_model.zig").offline(&model);
    defer model.deinit();
    const listing: synth.Models = .{ .offered = &.{ .{ .name = "big" }, .{ .name = "small" } } };

    try offerReviewModels(&model, listing);
    try testing.expect(!model.review_picker.open);

    model.review_models_requested = true;
    try offerReviewModels(&model, .{ .offered = listing.offered, .pending = 1 });
    try testing.expect(model.review_picker.open);
    try testing.expect(!model.review_models_requested);

    model.review_picker.select("small");
    try offerReviewModels(&model, .{ .offered = &.{ .{ .name = "big" }, .{ .name = "small" }, .{ .name = "tiny" } } });
    try testing.expectEqual(@as(usize, 4), model.review_picker.levels.len);
    try testing.expectEqualStrings("small", model.review_picker.selected().?);

    model.review_picker.close();
    try offerReviewModels(&model, listing);
    try testing.expect(!model.review_picker.open);
}
