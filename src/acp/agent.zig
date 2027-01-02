//! An ACP agent hosting one session at a time, for whoever is connected: the
//! TUI that spawned it, or an editor.
//!
//! The session is driven from one thread, which owns its loop, the database
//! connection and the provider client, and is the only thread that touches
//! them. Each connection has a reader thread, which parses messages into the
//! inbox, and a writer thread, which drains one outbox. Replies and
//! notifications share that outbox, so a client sees them in the order they
//! were made.

const std = @import("std");
const Hooks = @import("../core/hooks.zig");
const HooksCopy = @import("../core/hooks_copy.zig");
const ask_user = @import("../tools/ask.zig");
const HookStore = @import("../core/hook_store.zig");
const SlashCommand = @import("../core/slash_command.zig");
const paths = @import("../core/paths.zig");

const pkg = @import("pkg");
const mcp = @import("mcp");

const rpc = @import("rpc.zig");
const protocol = @import("protocol.zig");
const synth = @import("synth.zig");
const Providers = @import("providers.zig");
const ModelListing = @import("model_listing.zig");
const sockets = @import("sockets.zig");
const updates = @import("updates.zig");
const Config = @import("../core/config.zig");
const Conversation = @import("../core/conversation.zig");
const Database = @import("../core/database.zig");
const SessionLock = @import("../core/session_lock.zig");
const McpStore = @import("../core/mcp_store.zig");
const mention = @import("../core/mention.zig");
const Project = @import("../core/project.zig");
const skill = @import("../core/skill.zig");
const project_files = @import("../core/files.zig");
const agents = @import("../agent/agent.zig");
const Loop = @import("../agent/loop.zig");
const Stack = @import("../agent/stack.zig");
const catalog = @import("../provider/catalog.zig");
const chatgpt_auth = @import("../provider/chatgpt_auth.zig");
const SignInTask = @import("../provider/sign_in.zig");
const SignOutTask = @import("../provider/chatgpt_sign_out.zig");
const Provider = @import("../provider/provider.zig");
const mcp_tools = @import("../tools/mcp.zig");
const browser = @import("browser.zig");
const skill_tool = @import("../tools/skill.zig");
const shell = @import("../tools/shell.zig");
const tool = @import("../tools/tool.zig");

const Agent = @This();

/// Messages a session keeps in memory, as the TUI does. Older ones stay in
/// the database and page back in on request.
const max_messages: usize = 200;

/// How often a busy session is polled.
const poll_interval: std.Io.Duration = .fromMilliseconds(20);
/// What a client may have queued and unsent before it is cut off, rather
/// than the agent holding an unbounded backlog for it.
const max_outbox_bytes: usize = 64 * 1024 * 1024;

/// Sessions `session/list` returns.
const listed_sessions: usize = 50;
const checkout_page_size: usize = 50;

/// Where the session's provider client comes from.
pub const Source = union(enum) {
    /// The real thing, which a session may switch to another provider.
    providers: *Providers,
    /// A provider no session can switch away from. For tests.
    provider: Provider,
};

pub const Options = struct {
    config: *const Config,
    /// Used from the session's thread only.
    db: *Database,
    source: Source,
    home: ?[]const u8 = null,
    /// Where MCP tokens and on/off choices are kept.
    mcp_store: ?*McpStore = null,
    /// Where the session listens for clients besides the one that started
    /// the agent. Null for none.
    socket_dir: ?[]const u8 = null,
    /// A session whose last client was cut off runs on, to be attached to
    /// again. Not an editor's: an editor may be killed outright, never
    /// saying it is leaving, and its sessions must go with it.
    detaches: bool = true,
};

allocator: std.mem.Allocator,
io: std.Io,
options: Options,

/// Guards `connections`, `inbox` and `live`.
mutex: std.Io.Mutex = .init,
connections: std.ArrayList(*Connection) = .empty,
inbox: std.DoublyLinkedList = .{},
/// Raised for every message in, and every connection lost.
wake: std.Io.Event = .unset,
/// The live session's handle and project root, for what is answered off the
/// session's thread.
live: ?struct { handle: []u8, root: []u8 } = null,

session: ?*Session = null,
/// The live session's socket, while it has one.
listener: ?*sockets.Listener = null,
/// The permission request out for the call waiting on a decision.
asked: ?Asked = null,
/// Requests a tool put to a client and is waiting on, by id. Guarded by
/// `mutex`, as `next_id` is.
calls: std.AutoHashMapUnmanaged(i64, *ClientCall) = .empty,
/// Prompts answered when the turn they started or steered ends.
prompts: std.ArrayList(Prompting) = .empty,
next_id: i64 = 1,
next_connection_id: u64 = 1,
/// Says this process hosts the live session.
lock: ?SessionLock = null,

pub fn init(allocator: std.mem.Allocator, io: std.Io, options: Options) Agent {
    return .{ .allocator = allocator, .io = io, .options = options };
}

/// Join every connection and end the session. Called once `serve` returns.
pub fn deinit(self: *Agent) void {
    self.closeSession();
    for (self.connections.items) |connection| {
        connection.hangUp();
        connection.destroy();
    }
    self.connections.deinit(self.allocator);
    var leftover = self.inbox;
    while (leftover.popFirst()) |node| Inbound.of(node).destroy();
    self.prompts.deinit(self.allocator);
    self.calls.deinit(self.allocator);
}

/// Speak ACP over a pair of files, until `input` ends. Both are closed with
/// the connection, once if they are the same.
pub fn connect(self: *Agent, input: std.Io.File, output: std.Io.File) !void {
    return self.add(input, output, false);
}

fn add(self: *Agent, input: std.Io.File, output: std.Io.File, guest: bool) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.connections.ensureUnusedCapacity(self.allocator, 1);
    const connection = try Connection.create(self, input, output);
    connection.guest = guest;
    connection.serial = self.next_connection_id;
    self.next_connection_id += 1;
    self.connections.appendAssumeCapacity(connection);
}

/// A client on the session's socket. From the listener's thread.
fn accepted(context: *anyopaque, client: std.Io.File) void {
    const self: *Agent = @ptrCast(@alignCast(context));
    self.add(client, client, true) catch client.close(self.io);
}

/// Answer the connections until the last of them has gone.
pub fn serve(self: *Agent) void {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();

    while (true) {
        self.wake.reset();
        var gone = self.finishedConnections() catch std.ArrayList(*Connection).empty;
        defer gone.deinit(self.allocator);
        self.drainInbox();
        for (gone.items) |connection| self.drop(connection);
        if (self.connectionCount() == 0 and !self.reachable()) return;

        const arena = arena_state.allocator();
        if (self.session) |session| {
            session.step();
            session.publish(arena, true) catch |err| self.noticeFmt(.warning, "Could not report progress: {s}", .{@errorName(err)});
            self.settleAsked(arena);
            self.settlePrompts();
        }
        _ = arena_state.reset(.retain_capacity);

        const next_poll = if (self.session) |session| session.pollDelay() else null;
        if (next_poll) |delay| {
            self.wake.waitTimeout(self.io, .{ .duration = .{ .raw = delay, .clock = .awake } }) catch {};
        } else {
            self.wake.waitUncancelable(self.io);
        }
    }
}

/// Whether the live session runs on with no one connected, for a client cut
/// off to attach to again.
fn reachable(self: *const Agent) bool {
    return self.options.detaches and self.session != null and self.listener != null;
}

fn connectionCount(self: *Agent) usize {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.connections.items.len;
}

/// The connections whose reader has finished. Taken before the inbox is
/// drained: a reader finishes after queueing its last message, so nothing
/// of theirs is left behind once they are dropped.
fn finishedConnections(self: *Agent) !std.ArrayList(*Connection) {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var out: std.ArrayList(*Connection) = .empty;
    for (self.connections.items) |connection| {
        if (connection.finished.load(.acquire)) try out.append(self.allocator, connection);
    }
    return out;
}

/// Forget a connection that has gone, and free it. The last client leaving
/// on purpose ends the session.
fn drop(self: *Agent, connection: *Connection) void {
    const left = connection.leaving;
    if (self.asked) |*asked| asked.forget(connection);
    if (self.session) |session| if (session.model_switch) |waiting| {
        if (waiting.reply.connection == connection) session.cancelModelSwitch();
    };
    var at: usize = 0;
    while (at < self.prompts.items.len) {
        if (self.prompts.items[at].connection == connection) {
            var gone = self.prompts.orderedRemove(at);
            gone.deinit(self.allocator);
        } else at += 1;
    }
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = std.mem.indexOfScalar(*Connection, self.connections.items, connection).?;
        _ = self.connections.swapRemove(index);
        self.releaseCalls(connection);
    }
    connection.destroy();
    if (left and self.connectionCount() == 0) self.closeSession();
}

fn post(self: *Agent, inbound: *Inbound) void {
    self.mutex.lockUncancelable(self.io);
    self.inbox.append(&inbound.node);
    self.mutex.unlock(self.io);
    self.wake.set(self.io);
}

fn drainInbox(self: *Agent) void {
    var taken = blk: {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const taken = self.inbox;
        self.inbox = .{};
        break :blk taken;
    };
    while (taken.popFirst()) |node| {
        const inbound = Inbound.of(node);
        defer inbound.destroy();
        self.dispatch(inbound);
    }
}

fn dispatch(self: *Agent, inbound: *Inbound) void {
    const message = inbound.message;
    const connection = inbound.connection;
    const arena = inbound.arena.allocator();
    const method = message.method orelse return self.answered(connection, message);
    self.perform(connection, message.id, method, message.params, arena) catch |err| {
        const id = message.id orelse return self.noticeFmt(.@"error", "{s} failed: {s}", .{ method, describe(err) });
        switch (err) {
            error.InvalidParams => connection.fail(id, rpc.code.invalid_params, "invalid params"),
            error.MethodNotFound => connection.fail(id, rpc.code.method_not_found, "unknown method"),
            error.NotInitialized => connection.fail(id, rpc.code.invalid_request, "initialize first"),
            else => connection.fail(id, rpc.code.internal_error, describe(err)),
        }
    };
}

fn perform(self: *Agent, connection: *Connection, id: ?rpc.Id, method: []const u8, params: ?std.json.Value, arena: std.mem.Allocator) !void {
    const eql = std.mem.eql;
    if (eql(u8, method, protocol.method.initialize)) return self.initialize(connection, try need(id), try rpc.parse(protocol.Initialize, arena, params));
    if (connection.dialect == null) {
        if (id == null) return;
        return error.NotInitialized;
    }

    if (eql(u8, method, protocol.method.session_cancel)) {
        const session = try self.sessionFor((try rpc.parse(protocol.SessionId, arena, params)).sessionId);
        try session.stack.loop.cancel();
        return;
    }
    if (eql(u8, method, protocol.method.cancel_request)) {
        return self.cancelRequest(connection, (try rpc.parse(protocol.CancelRequest, arena, params)).requestId);
    }
    if (eql(u8, method, synth.method.leave)) {
        connection.leaving = true;
        return;
    }
    const asked = try need(id);
    if (eql(u8, method, protocol.method.session_new)) {
        if (connection.guest) return error.HostsOneSession;
        const request = try rpc.parse(protocol.NewSession, arena, params);
        if (!std.fs.path.isAbsolute(request.cwd)) return error.RelativeCwd;
        const session = try self.open(request.cwd, null, try mcpServers(arena, request.mcpServers));
        connection.reply(asked, protocol.SessionSetup{
            .sessionId = session.handle,
            .modes = session.modes(),
            .configOptions = try session.configOptions(arena),
        });
        connection.joined = true;
        return session.welcome(arena, connection);
    }
    const loads = eql(u8, method, protocol.method.session_load);
    if (loads or eql(u8, method, protocol.method.session_resume)) {
        const request = try rpc.parse(protocol.LoadSession, arena, params);
        if (connection.guest) _ = try self.sessionFor(request.sessionId);
        const session = try self.open(request.cwd, request.sessionId, try mcpServers(arena, request.mcpServers));
        if (loads and connection.dialect == .standard) try session.replay(arena, connection);
        connection.reply(asked, protocol.Loaded{
            .modes = session.modes(),
            .configOptions = try session.configOptions(arena),
        });
        connection.joined = true;
        return session.welcome(arena, connection);
    }
    if (eql(u8, method, protocol.method.session_delete)) {
        if (connection.guest) return error.HostsOneSession;
        try self.deleteSession((try rpc.parse(protocol.SessionId, arena, params)).sessionId);
        return connection.reply(asked, protocol.Empty{});
    }
    if (eql(u8, method, protocol.method.session_list)) {
        return connection.reply(asked, try self.listSessions(arena, try rpc.parse(protocol.ListSessions, arena, params)));
    }
    if (eql(u8, method, protocol.method.session_close)) {
        _ = try self.sessionFor((try rpc.parse(protocol.SessionId, arena, params)).sessionId);
        self.closeSession();
        return connection.reply(asked, protocol.Empty{});
    }
    if (eql(u8, method, protocol.method.session_prompt)) {
        const request = try rpc.parse(protocol.Prompt, arena, params);
        try (try self.sessionFor(request.sessionId)).prompt(arena, connection, request.prompt);
        const owned = try Prompting.init(self.allocator, connection, asked);
        self.prompts.append(self.allocator, owned) catch |err| {
            var unsent = owned;
            unsent.deinit(self.allocator);
            return err;
        };
        return;
    }
    if (eql(u8, method, protocol.method.session_set_mode)) {
        const request = try rpc.parse(protocol.SetMode, arena, params);
        const session = try self.sessionFor(request.sessionId);
        if (session.stack.loop.isBusy()) return error.Busy;
        try session.stack.loop.useAgent(request.modeId);
        return connection.reply(asked, protocol.Empty{});
    }
    if (eql(u8, method, protocol.method.session_set_config_option)) {
        const request = try rpc.parse(protocol.SetConfigOption, arena, params);
        const session = try self.sessionFor(request.sessionId);
        return session.setConfigOption(request, connection, asked, arena);
    }
    if (eql(u8, method, synth.method.project_history)) {
        const request = try rpc.parse(synth.ProjectHistory.Request, arena, params);
        return connection.reply(asked, try self.projectHistory(arena, request.paginate));
    }
    if (eql(u8, method, synth.method.project_history_page)) {
        const request = try rpc.parse(synth.ProjectHistory.PageRequest, arena, params);
        return connection.reply(asked, try self.projectHistoryPage(arena, request));
    }
    if (eql(u8, method, synth.method.session_handoff)) {
        const request = try rpc.parse(synth.SessionHandoff.Request, arena, params);
        if (connection.guest) _ = try self.sessionFor(request.handle);
        return connection.reply(asked, try self.sessionHandoff(arena, request));
    }
    if (std.mem.startsWith(u8, method, "_synth/")) return self.performSynth(connection, asked, method, params, arena);
    return error.MethodNotFound;
}

fn projectMemory(loop: *Loop, a: std.mem.Allocator, request: synth.ProjectMemory) ![]const u8 {
    const db = loop.db orelse return error.NoDatabase;
    const project = loop.project_id orelse return error.NoRepository;
    const Memory = Database.Memory;
    if (!try Memory.available(db.conn, project)) return error.NoRepository;
    switch (request.action) {
        .add => {
            const id = try loop.rememberProject(a, request.text);
            return std.fmt.allocPrint(a, "Saved project memory #{d}. Undo: `/memory undo {d}`", .{ id, id });
        },
        .edit, .forget => {
            const id = request.id orelse return error.InvalidParams;
            const changed = if (request.action == .edit)
                try loop.editProjectMemory(a, id, request.text)
            else
                try Memory.forget(db.conn, project, id);
            if (!changed) return std.fmt.allocPrint(a, "No project memory #{d}.", .{id});
            return std.fmt.allocPrint(a, "{s} project memory #{d}.", .{ if (request.action == .edit) "Updated" else "Forgot", id });
        },
        .list => {
            const notes = try Memory.list(db.conn, a, project, -1);
            if (notes.len == 0) return "No project memories. Add one with `/remember <note>`.";
            var out: std.Io.Writer.Allocating = .init(a);
            try out.writer.writeAll("**Project memory** — `/memory edit <id> <note>` or `/memory forget <id>`\n\n");
            const head = Memory.Snapshot.head(a, loop.io, loop.project_root);
            for (notes) |note| {
                try out.writer.print("- **#{d}** {s} ({s}; ", .{ note.id, note.body, @tagName(note.kind) });
                try note.formatSource(&out.writer);
                if (note.snapshot.stale(a, loop.io, loop.project_root, head)) try out.writer.writeAll("; possibly stale");
                try out.writer.writeAll(")\n");
            }
            return out.written();
        },
    }
}

/// A request from synth's extension. Each names the session it is for.
fn performSynth(self: *Agent, connection: *Connection, id: rpc.Id, method: []const u8, params: ?std.json.Value, arena: std.mem.Allocator) !void {
    const eql = std.mem.eql;
    const m = synth.method;
    const session = try self.sessionFor((try rpc.parse(protocol.SessionId, arena, params)).sessionId);
    const loop = &session.stack.loop;

    if (eql(u8, method, m.project_memory)) {
        const request = try rpc.parse(synth.ProjectMemory, arena, params);
        return connection.reply(id, try projectMemory(loop, arena, request));
    } else if (eql(u8, method, m.compact)) {
        try loop.compact();
    } else if (eql(u8, method, m.detach)) {
        if (self.listener == null) return error.Unreachable;
    } else if (eql(u8, method, m.rename)) {
        try loop.rename((try rpc.parse(synth.Rename, arena, params)).title);
    } else if (eql(u8, method, m.providers)) {
        return connection.reply(id, try (try session.providerSource()).states(arena, self.options.db));
    } else if (eql(u8, method, m.connect_provider)) {
        try session.connectProvider(try rpc.parse(synth.ConnectProvider, arena, params));
    } else if (eql(u8, method, m.cancel_sign_in)) {
        if (session.sign_in) |task| task.cancel();
    } else if (eql(u8, method, m.sign_out)) {
        try session.signOut((try rpc.parse(synth.SignOutProvider, arena, params)).provider);
    } else if (eql(u8, method, m.toggle_mcp)) {
        try session.toggleMcp((try rpc.parse(synth.ToggleMcp, arena, params)).name);
    } else if (eql(u8, method, m.models)) {
        return connection.reply(id, try session.models(arena, (try rpc.parse(synth.ListModels, arena, params)).recent));
    } else if (eql(u8, method, m.load_tool_result)) {
        const asked = try rpc.parse(synth.LoadToolResult, arena, params);
        return connection.reply(id, try session.loadToolResult(arena, asked.seq, asked.call));
    } else if (eql(u8, method, m.load_image)) {
        const asked = try rpc.parse(synth.LoadImage, arena, params);
        return connection.reply(id, try session.loadImage(arena, asked.seq, asked.index));
    } else if (eql(u8, method, m.load_attachment)) {
        const asked = try rpc.parse(synth.LoadAttachment, arena, params);
        return connection.reply(id, try session.loadAttachment(arena, asked.seq, asked.index));
    } else if (eql(u8, method, m.load_thinking)) {
        return connection.reply(id, try session.loadThinking(arena, (try rpc.parse(synth.LoadThinking, arena, params)).seq));
    } else if (eql(u8, method, m.subagent)) {
        const asked = try rpc.parse(synth.Subagent, arena, params);
        return connection.reply(id, try session.subagentTranscript(arena, asked.seq, asked.call));
    } else if (eql(u8, method, m.page_history)) {
        const asked = try rpc.parse(synth.PageHistory, arena, params);
        return connection.reply(id, try session.loadHistory(arena, asked.before_seq, asked.limit));
    } else if (eql(u8, method, m.search)) {
        const asked = try rpc.parse(synth.Search, arena, params);
        return connection.reply(id, try session.search(arena, asked.query, asked.limit));
    } else if (eql(u8, method, m.set_review_model)) {
        const asked = try rpc.parse(synth.SetReviewModel, arena, params);
        try session.chooseReviewModel(asked.model);
        try session.publish(arena, true);
    } else if (eql(u8, method, m.set_approval_mode)) {
        const asked = try rpc.parse(synth.SetApprovalMode, arena, params);
        session.stack.loop.setApprovals(asked.mode);
        try session.publish(arena, true);
    } else if (eql(u8, method, m.checkpoints)) {
        return connection.reply(id, try session.checkpoints(arena));
    } else if (eql(u8, method, m.rewind)) {
        const asked = try rpc.parse(synth.Rewind, arena, params);
        const revision: synth.RewindRevision = .{ .generation = session.rewind_generation, .next_seq = loop.conversation.next_seq };
        if (asked.apply) {
            if (loop.isBusy() or session.stack.runner.busy() or self.prompts.items.len != 0) return error.Busy;
            if (asked.revision) |expected| {
                if (!std.meta.eql(expected, revision)) return error.StaleRewind;
            } else if (asked.mode.dropsConversation()) return error.StaleRewind;
        }
        const prompt = try loop.rewindPrompt(arena, asked.seq);
        if (asked.apply) session.rewind_generation +%= 1;
        const restores = if (!asked.apply)
            try loop.rewindFiles(arena, asked.seq, false)
        else switch (asked.mode) {
            .files => try loop.rewind(arena, asked.seq, true),
            .both => try loop.rewindFiles(arena, asked.seq, true),
            .conversation => &.{},
        };
        const files = try arena.alloc(synth.RewindFile, restores.len);
        for (restores, files) |file, *out| out.* = .{
            .path = projectRelative(loop.project_root, file.path),
            .changed = file.changed,
            .removed = file.removed,
        };
        const dropped = asked.apply and asked.mode.dropsConversation();
        if (dropped) {
            try loop.rewindConversation(arena, asked.seq);
            var sent = session.sent.keyIterator();
            while (sent.next()) |seq| if (seq.* >= asked.seq) {
                session.sent.removeByPtr(seq);
            };
            var calls = session.told_calls.keyIterator();
            while (calls.next()) |place| if (place.seq >= asked.seq) {
                session.told_calls.removeByPtr(place);
            };
            try self.sendSnapshots(session);
        }
        if (asked.apply and files.len > 0) self.noticeFmt(.info, "Put back {d} file{s} as before that prompt", .{ files.len, if (files.len == 1) "" else "s" });
        return connection.reply(id, synth.RewindResult{ .files = files, .has_state = prompt.has_state, .revision = revision, .prompt = if (dropped) prompt.text else null });
    } else if (eql(u8, method, m.change_directory) or eql(u8, method, m.add_directory)) {
        const asked = try rpc.parse(synth.Directory, arena, params);
        const action: Session.DirectoryAction = if (eql(u8, method, m.change_directory)) .change else .add;
        try session.applyDirectory(action, asked.path, asked.source, false);
        try session.publish(arena, true);
    } else if (eql(u8, method, m.hooks)) {
        const asked = try rpc.parse(synth.Hooks, arena, params);
        return connection.reply(id, try session.stack.manageHooks(arena, asked.action, asked.id));
    } else if (eql(u8, method, m.approvals)) {
        return connection.reply(id, try session.allowances(arena));
    } else if (eql(u8, method, m.set_approvals)) {
        const asked = try rpc.parse(synth.SetApprovals, arena, params);
        try session.changeAllowances(asked.remove, asked.add);
        return connection.reply(id, try session.allowances(arena));
    } else return error.MethodNotFound;
    connection.reply(id, protocol.Empty{});
}

/// A model as a client without synth's extension picks it, when it may come
/// from any provider: `<catalog id>/<model>`. Model names can hold `/`
/// themselves; catalog ids never do. Plain when there is no provider to name.
fn modelValue(arena: std.mem.Allocator, provider_id: []const u8, model: []const u8) ![]const u8 {
    if (provider_id.len == 0) return model;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ provider_id, model });
}

const Chosen = struct { provider: ?[]const u8, model: []const u8 };

fn chosenModel(value: []const u8) Chosen {
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return .{ .provider = null, .model = value };
    const id = value[0..slash];
    if (catalog.find(id) == null) return .{ .provider = null, .model = value };
    return .{ .provider = id, .model = value[slash + 1 ..] };
}

fn offers(offered: []const synth.Offered, provider_id: []const u8, model: []const u8) bool {
    for (offered) |entry| {
        if (std.mem.eql(u8, entry.provider_id, provider_id) and std.mem.eql(u8, entry.name, model)) return true;
    }
    return false;
}

fn seen(earlier: []const synth.Offered, provider_id: []const u8) bool {
    for (earlier) |entry| {
        if (std.mem.eql(u8, entry.provider_id, provider_id)) return true;
    }
    return false;
}

fn need(id: ?rpc.Id) !rpc.Id {
    return id orelse error.InvalidRequest;
}

fn initialize(self: *Agent, connection: *Connection, id: rpc.Id, request: protocol.Initialize) !void {
    _ = self;
    const asked = if (request._meta) |meta| meta.synth else null;
    if (asked) |hello| {
        if (hello.protocol != synth.version) {
            var buffer: [96]u8 = undefined;
            const reason = std.fmt.bufPrint(&buffer, "synth extension {d} asked for, this agent speaks {d}", .{ hello.protocol, synth.version }) catch "synth extension version mismatch";
            return connection.fail(id, rpc.code.invalid_params, reason);
        }
    }
    connection.dialect = if (asked != null) .synth else .standard;
    connection.forms = request.clientCapabilities.drawsForms();
    if (request.clientCapabilities.fs) |fs| {
        connection.reads_files = fs.readTextFile;
        connection.writes_files = fs.writeTextFile;
    }
    connection.terminals = request.clientCapabilities.terminal;
    connection.browser = if (asked) |hello| hello.browser else false;
    connection.notices = request.clientCapabilities.session.notices != null;
    connection.compactions = request.clientCapabilities.session.compaction != null;
    connection.reply(id, protocol.Initialized{
        .agentInfo = .{ .name = pkg.name, .version = pkg.version },
        ._meta = if (asked != null) .{ .synth = .{ .protocol = synth.version } } else null,
    });
}

/// The live session, when `id` names it.
/// Delete stored session `handle`, closing it first if it is live here. One
/// another process hosts is refused: its lock cannot be taken.
fn deleteSession(self: *Agent, handle: []const u8) !void {
    const db = self.options.db;
    const live_here = if (self.session) |session| std.mem.eql(u8, session.handle, handle) else false;
    if (live_here) self.closeSession();
    const id = try db.sessionByHandle(handle) orelse {
        if (live_here) return;
        return error.UnknownSession;
    };
    const lock = try db.lockSession(handle);
    defer lock.release(self.io);
    try db.deleteLockedSession(id, handle);
}

fn sessionFor(self: *Agent, id: []const u8) !*Session {
    const session = self.session orelse return error.UnknownSession;
    if (!std.mem.eql(u8, session.handle, id)) return error.UnknownSession;
    return session;
}

/// The servers a client asked for, as synth reaches them. One synth cannot
/// reach (SSE) is left out rather than failing the session.
fn mcpServers(arena: std.mem.Allocator, wanted: []const protocol.McpServer) ![]const mcp_tools.Server {
    var servers: std.ArrayList(mcp_tools.Server) = .empty;
    for (wanted) |server| {
        if (server.name.len == 0) continue;
        const transport = try transportOf(arena, server) orelse continue;
        try servers.append(arena, .{ .name = server.name, .transport = transport });
    }
    return servers.items;
}

fn transportOf(arena: std.mem.Allocator, server: protocol.McpServer) !?mcp_tools.Server.Transport {
    if (server.command) |command| return .{ .stdio = .{
        .command = command,
        .args = server.args,
        .env = try pairs(mcp_tools.Server.EnvPair, arena, server.env),
    } };
    const url = server.url orelse return null;
    if (!std.mem.eql(u8, server.type orelse "", "http")) return null;
    return .{ .http = .{ .url = url, .headers = try pairs(std.http.Header, arena, server.headers) } };
}

fn pairs(comptime Pair: type, arena: std.mem.Allocator, given: []const protocol.NameValue) ![]const Pair {
    const out = try arena.alloc(Pair, given.len);
    for (given, out) |pair, *converted| converted.* = .{ .name = pair.name, .value = pair.value };
    return out;
}

/// Make the session in `cwd` - a new one, or the stored one `handle` names -
/// the live one, and send every synth client its snapshot. A session already
/// live is kept rather than built again, with the MCP servers it has.
fn open(self: *Agent, cwd: []const u8, handle: ?[]const u8, servers: []const mcp_tools.Server) !*Session {
    if (handle) |wanted| {
        if (self.session) |session| {
            if (std.mem.eql(u8, session.handle, wanted)) {
                try self.sendSnapshots(session);
                return session;
            }
        }
    }
    if (self.options.source == .providers) {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        try self.options.source.providers.start(arena_state.allocator(), self.options.db);
    }

    const db = self.options.db;
    var fresh: [Database.public_id_bytes]u8 = undefined;
    const id: ?i64, const where: []const u8, const taken: []const u8 = if (handle) |wanted| blk: {
        const id = try db.sessionByHandle(wanted) orelse return error.UnknownSession;
        break :blk .{ id, try db.sessionCwd(id, self.allocator), wanted };
    } else blk: {
        const resolved = try std.Io.Dir.cwd().realPathFileAlloc(self.io, cwd, self.allocator);
        defer self.allocator.free(resolved);
        break :blk .{ null, try self.allocator.dupe(u8, resolved), db.newPublicId(&fresh) };
    };
    defer self.allocator.free(where);

    const checkout = if (id) |stored| try db.sessionCheckout(stored, self.allocator) else null;
    defer if (checkout) |root| self.allocator.free(root);
    if (checkout) |root| try checkResumeDirectories(self.io, root, where);

    const lock = try db.lockSession(taken);
    const session = Session.create(self, id, taken, where, checkout, servers) catch |err| {
        lock.release(self.io);
        return err;
    };
    self.closeSession();
    self.session = session;
    self.lock = lock;
    errdefer self.closeSession();
    try self.share(session);

    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    try session.publish(arena_state.allocator(), false);
    try self.sendSnapshots(session);
    self.listen(session);
    return session;
}

/// Listen for other clients on the session's socket. A session no other
/// client can reach still runs, and its clients are told why.
fn listen(self: *Agent, session: *Session) void {
    const socket_dir = self.options.socket_dir orelse return;
    self.startListening(socket_dir, session.handle) catch |err| {
        self.noticeFmt(.warning, "Other terminals cannot reach this session: {s}", .{describe(err)});
    };
}

fn startListening(self: *Agent, socket_dir: []const u8, handle: []const u8) !void {
    try sockets.ensureDir(self.io, socket_dir);
    const path = try sockets.pathFor(self.allocator, socket_dir, handle);
    defer self.allocator.free(path);
    self.listener = try sockets.Listener.start(self.allocator, self.io, path, self, accepted);
}

/// Stop listening, and hang up on the clients that came in that way: the
/// session they came for is over.
fn stopListening(self: *Agent) void {
    const listener = self.listener orelse return;
    self.listener = null;
    listener.stop();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.connections.items) |connection| {
        if (connection.guest) connection.hangUp();
    }
}

fn share(self: *Agent, session: *Session) !void {
    const handle = try self.allocator.dupe(u8, session.handle);
    errdefer self.allocator.free(handle);
    const root = try self.allocator.dupe(u8, session.stack.project.root);
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.live = .{ .handle = handle, .root = root };
}

fn shareDirectory(self: *Agent, path: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const live = if (self.live) |*value| value else return;
    if (std.mem.eql(u8, live.root, path)) return;
    const owned = try self.allocator.dupe(u8, path);
    self.allocator.free(live.root);
    live.root = owned;
}

fn unshare(self: *Agent) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const live = self.live orelse return;
    self.allocator.free(live.handle);
    self.allocator.free(live.root);
    self.live = null;
}

/// End the live session, answering whatever was waiting on it.
fn closeSession(self: *Agent) void {
    const session = self.session orelse return;
    self.stopListening();
    self.withdraw();
    for (self.prompts.items) |*waiting| {
        waiting.connection.reply(waiting.id, protocol.Prompted{ .stopReason = .cancelled });
        waiting.deinit(self.allocator);
    }
    self.prompts.clearRetainingCapacity();
    if (session.model_switch) |waiting| {
        waiting.reply.connection.fail(waiting.reply.id, rpc.code.request_cancelled, "cancelled");
        session.cancelModelSwitch();
    }
    self.unshare();
    self.session = null;
    session.destroy();
    if (self.lock) |lock| lock.release(self.io);
    self.lock = null;
}

fn sendSnapshots(self: *Agent, session: *Session) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena_state.deinit();
    const snapshot = try session.snapshot(arena_state.allocator());
    var encoded: std.Io.Writer.Allocating = .init(arena_state.allocator());
    try rpc.notify(&encoded.writer, synth.method.snapshot, snapshot);
    self.broadcast(.synth, encoded.written());
}

/// What a client is sent as the session changes: `session/update`, or
/// synth's extension in its place.
const Dialect = enum { standard, synth };

/// Who a line is for: the clients speaking a dialect, or those without
/// synth's extension that asked for a kind of update.
const Audience = enum { synth, standard, notices, compactions };

fn hears(connection: *const Connection, audience: Audience) bool {
    return switch (audience) {
        .synth => connection.dialect == .synth,
        .standard => connection.dialect == .standard,
        .notices => connection.dialect == .standard and connection.notices,
        .compactions => connection.dialect == .standard and connection.compactions,
    };
}

fn broadcast(self: *Agent, audience: Audience, line: []const u8) void {
    self.broadcastLine(audience, line, false);
}

fn broadcastLine(self: *Agent, audience: Audience, line: []const u8, preview_status: bool) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.connections.items) |connection| {
        if (hears(connection, audience)) connection.pushLine(line, preview_status);
    }
}

fn notifyAll(self: *Agent, audience: Audience, method: []const u8, params: anytype) void {
    var encoded: std.Io.Writer.Allocating = .init(self.allocator);
    defer encoded.deinit();
    rpc.notify(&encoded.writer, method, params) catch return;
    self.broadcast(audience, encoded.written());
}

fn noticeFmt(self: *Agent, severity: protocol.Severity, comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch {
        const owned = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(owned);
        return self.notice(severity, owned);
    };
    self.notice(severity, text);
}

fn notice(self: *Agent, severity: protocol.Severity, text: []const u8) void {
    const session = self.session orelse return;
    if (text.len == 0) return;
    self.notifyAll(.synth, synth.method.notice, synth.Notice{ .sessionId = session.handle, .text = text });
    session.tellTo(.notices, .{ .notice = .{ .severity = severity, .title = text } });
}

/// Answer the prompts waiting on the session once it has nothing left to do
/// for them, with how the last turn ended.
fn settlePrompts(self: *Agent) void {
    if (self.prompts.items.len == 0) return;
    const session = self.session orelse return;
    const loop = &session.stack.loop;
    if (loop.isBusy() or loop.pendingSteering().len > 0) return;

    const outcome = loop.outcome orelse .done;
    for (self.prompts.items) |*waiting| {
        switch (outcome) {
            .done => waiting.connection.reply(waiting.id, protocol.Prompted{ .stopReason = .end_turn }),
            .cancelled => waiting.connection.reply(waiting.id, protocol.Prompted{ .stopReason = .cancelled }),
            .halted => waiting.connection.reply(waiting.id, protocol.Prompted{ .stopReason = .max_turn_requests }),
            .failed => waiting.connection.fail(waiting.id, rpc.code.internal_error, if (loop.last_error) |err| describe(err) else "the turn failed"),
        }
        waiting.deinit(self.allocator);
    }
    self.prompts.clearRetainingCapacity();
}

fn cancelRequest(self: *Agent, connection: *Connection, request: std.json.Value) void {
    const id = rpc.Id.from(request) orelse return;
    if (self.session) |session| if (session.model_switch) |waiting| {
        if (waiting.reply.connection == connection and waiting.reply.id.eql(id)) {
            connection.fail(id, rpc.code.request_cancelled, "cancelled");
            session.cancelModelSwitch();
            return;
        }
    };
    for (self.prompts.items, 0..) |*waiting, at| {
        if (waiting.connection != connection or !waiting.id.eql(id)) continue;
        connection.fail(waiting.id, rpc.code.request_cancelled, "cancelled");
        var gone = self.prompts.orderedRemove(at);
        gone.deinit(self.allocator);
        return;
    }
}

/// Ask every client about the call waiting on a person, including one that
/// joins while it waits; and take the request back from all of them once it
/// is no longer waiting.
fn settleAsked(self: *Agent, arena: std.mem.Allocator) void {
    const session = self.session orelse return self.withdraw();
    const waiting = session.waitingCall();
    if (self.asked) |*asked| {
        if (waiting) |call| {
            if (asked.isFor(call)) return self.put(arena, session, asked, call) catch |err| self.noticeFmt(.warning, "Could not ask: {s}", .{@errorName(err)});
        }
        self.withdraw();
    }
    const call = waiting orelse return;
    self.ask(arena, session, call) catch |err| self.noticeFmt(.warning, "Could not ask: {s}", .{@errorName(err)});
}

/// A question goes only to clients that draw forms. With clients connected
/// and none of them able to answer, the model is told so rather than left
/// waiting on someone who cannot.
fn ask(self: *Agent, arena: std.mem.Allocator, session: *Session, waiting: Session.Waiting) !void {
    var asked: Asked = .{ .for_answer = waiting.for_answer, .seq = waiting.seq, .call = waiting.call };
    errdefer asked.deinit(self.allocator);
    try self.put(arena, session, &asked, waiting);
    if (asked.for_answer and asked.requests.items.len == 0 and asked.considered.items.len > 0) {
        asked.deinit(self.allocator);
        return session.stack.loop.answerWithSource(.{ .text = unanswerable });
    }
    self.asked = asked;
}

/// Put the waiting call to every client that has said hello and not yet
/// been considered for it, noting each request in `asked`.
fn put(self: *Agent, arena: std.mem.Allocator, session: *Session, asked: *Asked, waiting: Session.Waiting) !void {
    var fresh: std.ArrayList(*Connection) = .empty;
    {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.connections.items) |connection| {
            if (!connection.joined or asked.considers(connection)) continue;
            try fresh.append(arena, connection);
        }
    }
    if (fresh.items.len == 0) return;

    try asked.considered.ensureUnusedCapacity(self.allocator, fresh.items.len);
    try asked.requests.ensureUnusedCapacity(self.allocator, fresh.items.len);
    if (waiting.for_answer) {
        const question = try updates.question(arena, session.handle, waiting.seq, waiting.call, waiting.tool);
        for (fresh.items) |connection| {
            asked.considered.appendAssumeCapacity(connection);
            if (connection.forms) self.putTo(asked, connection, protocol.method.elicitation_create, question);
        }
        return;
    }
    const permission: protocol.RequestPermission = .{
        .sessionId = session.handle,
        .toolCall = try updates.toolCall(arena, session.stack.project.root, waiting.seq, waiting.call, waiting.tool),
        .options = try updates.permissionOptions(arena, try session.pendingProposals(arena)),
    };
    for (fresh.items) |connection| {
        asked.considered.appendAssumeCapacity(connection);
        self.putTo(asked, connection, protocol.method.session_request_permission, permission);
    }
}

fn putTo(self: *Agent, asked: *Asked, connection: *Connection, method: []const u8, params: anytype) void {
    self.mutex.lockUncancelable(self.io);
    const id = self.next_id;
    self.next_id += 1;
    self.mutex.unlock(self.io);
    asked.requests.appendAssumeCapacity(.{ .connection = connection, .id = id });
    connection.request(.{ .number = id }, method, params);
}

/// Take back every request still out.
fn withdraw(self: *Agent) void {
    var asked = self.asked orelse return;
    self.asked = null;
    defer asked.deinit(self.allocator);
    for (asked.requests.items) |out| {
        out.connection.notify(protocol.method.cancel_request, protocol.CancelRequest{ .requestId = .{ .integer = out.id } });
    }
}

const declined = "The user chose not to answer.";
const unanswerable = "No one connected can answer questions. Decide for yourself, and say what you assumed.";

/// A reply from a client: the only requests the agent makes are for a
/// decision or an answer, and only the one still out for the waiting call
/// counts.
fn answered(self: *Agent, connection: *Connection, message: rpc.Message) void {
    const id = message.id orelse return;
    const asked = if (self.asked) |*asked| asked else return;
    const index = asked.find(connection, id) orelse return;
    if (message.err != null) return;
    const session = self.session orelse return;
    const loop = &session.stack.loop;

    if (asked.for_answer) {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const call = loop.pendingQuestion() orelse return;
        const has_options = ask_user.options(arena_state.allocator(), call.arguments).len > 0;
        const response = updates.answerOf(arena_state.allocator(), message.result, has_options) catch null;
        _ = asked.requests.swapRemove(index);
        self.withdraw();
        loop.answerWithSource(response orelse .{ .text = declined }) catch |err| self.noticeFmt(.warning, "Could not answer: {s}", .{@errorName(err)});
        return;
    }
    const chosen = protocol.chosenOption(message.result) orelse return;
    const decision = updates.decisionOf(chosen) orelse return;
    _ = asked.requests.swapRemove(index);
    self.withdraw();
    loop.decide(decision) catch |err| self.noticeFmt(.warning, "Could not decide: {s}", .{@errorName(err)});
}

fn sessionHandoff(self: *Agent, arena: std.mem.Allocator, request: synth.SessionHandoff.Request) !synth.SessionHandoff.Preview {
    const db = self.options.db;
    const active = if (self.session) |session| std.mem.eql(u8, session.handle, request.handle) else false;
    const lock = if (!active and request.action != .view) try db.lockSession(request.handle) else null;
    defer if (lock) |held| held.release(self.io);
    const id = try db.sessionByHandle(request.handle) orelse return error.UnknownSession;
    if (request.action != .view) {
        if (active and self.session.?.stack.loop.isBusy()) return error.Busy;
        const previous = try handoffRevision(arena, try db.loadHandoff(arena, id));
        if ((previous == null) != (request.expected == null) or
            (previous != null and !std.mem.eql(u8, previous.?, request.expected.?))) return error.HandoffChanged;
        switch (request.action) {
            .view => unreachable,
            .edit => try db.editHandoff(arena, id, try Database.Handoff.parseEditorText(arena, request.edited)),
            .clear => try db.clearHandoff(id),
        }
    }

    const root = try db.sessionCheckout(id, arena);
    const project = try Project.atCheckout(arena, self.io, root);
    const branch = if (project) |p| p.branch orelse (if (p.vcs == .git) "detached" else "not a Git checkout") else "checkout unavailable";
    var buf: std.Io.Writer.Allocating = .init(arena);
    const out = &buf.writer;
    try out.print("Checkout: {s}\nBranch: {s}\n\n", .{ root, branch });
    const draft = try db.loadHandoff(arena, id);
    if (draft) |handoff| try (try db.handoffViewFor(arena, id, handoff)).print(out) else try out.writeAll("No saved handoff.\n");
    return .{
        .handle = request.handle,
        .text = try @import("../core/ansi.zig").clean(arena, buf.written()),
        .editable = try Database.Handoff.editorText(arena, if (draft) |handoff| handoff.notes else .{}),
        .revision = try handoffRevision(arena, draft),
    };
}

fn handoffRevision(arena: std.mem.Allocator, draft: ?Database.Handoff.Draft) !?[]const u8 {
    const value = draft orelse return null;
    const json = try std.json.Stringify.valueAlloc(arena, value, .{});
    return try std.fmt.allocPrint(arena, "{x}", .{std.hash.Wyhash.hash(0, json)});
}

fn projectHistory(self: *Agent, arena: std.mem.Allocator, paginate: bool) !synth.ProjectHistory {
    const db = self.options.db;
    const rows = try db.recentCheckouts(arena, 30);
    const checkouts = try arena.alloc(synth.ProjectHistory.Checkout, rows.len);
    for (rows, checkouts) |row, *out| {
        const availability = try directoryAvailability(self.io, row.root);
        const project = if (availability == .present) try Project.atCheckout(arena, self.io, row.root) else null;
        const page = try self.checkoutHistory(arena, row.root, row.id, availability, null, paginate);
        const path = row.repository_path orelse row.root;
        const label = if (std.mem.eql(u8, std.fs.path.basename(path), ".git")) std.fs.path.dirname(path) orelse path else path;
        const name = std.fs.path.basename(label);
        out.* = .{
            .root = row.root,
            .repository_id = row.repository_id,
            .repository_name = if (name.len == 0) label else name,
            .branch = if (project) |p| p.branch else null,
            .detached = if (project) |p| p.git_common_dir != null and p.branch == null else false,
            .availability = availability,
            .sessions = page.sessions,
            .next = page.next,
        };
    }
    return .{ .checkouts = checkouts };
}

fn projectHistoryPage(self: *Agent, arena: std.mem.Allocator, request: synth.ProjectHistory.PageRequest) !synth.ProjectHistory.Page {
    const id = (try self.options.db.projectByRoot(request.root)) orelse return error.InvalidParams;
    if (request.before.checkout_id != id) return error.InvalidParams;
    const availability = try directoryAvailability(self.io, request.root);
    return self.checkoutHistory(arena, request.root, id, availability, .{
        .updated_at = request.before.updated_at,
        .public_id = request.before.public_id,
        .row_id = request.before.row_id,
    }, true);
}

fn checkoutHistory(
    self: *Agent,
    arena: std.mem.Allocator,
    root: []const u8,
    checkout_id: i64,
    availability: synth.ProjectHistory.Availability,
    before: ?Database.CheckoutCursor,
    paginate: bool,
) !synth.ProjectHistory.Page {
    const db = self.options.db;
    const history = try db.checkoutSessions(arena, checkout_id, before, if (paginate) checkout_page_size + 1 else null);
    const count = if (paginate) @min(history.len, checkout_page_size) else history.len;
    const sessions = try arena.alloc(synth.ProjectHistory.Session, count);
    for (history[0..count], sessions) |found, *stored| stored.* = .{
        .handle = found.handle,
        .title = found.title,
        .cwd = found.cwd,
        .live = db.isSessionHeld(found.handle),
        .has_open_todos = found.has_open_todos,
        .available = availability == .present and (std.mem.eql(u8, found.cwd, root) or
            try directoryAvailability(self.io, found.cwd) == .present),
    };
    const next: ?synth.ProjectHistory.Cursor = if (history.len > count) blk: {
        const last = history[count - 1];
        break :blk .{
            .checkout_id = checkout_id,
            .updated_at = last.updated_at,
            .public_id = last.handle,
            .row_id = last.row_id,
        };
    } else null;
    return .{ .root = root, .sessions = sessions, .next = next };
}

fn directoryAvailability(io: std.Io, path: []const u8) !synth.ProjectHistory.Availability {
    const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => .missing,
        error.Canceled => error.Canceled,
        else => .unavailable,
    };
    dir.close(io);
    return .present;
}

fn checkResumeDirectories(io: std.Io, root: []const u8, cwd: []const u8) !void {
    if (try directoryAvailability(io, root) != .present) return error.CheckoutUnavailable;
    if (!std.mem.eql(u8, root, cwd) and try directoryAvailability(io, cwd) != .present) return error.SessionCwdUnavailable;
}

/// What `session/list` returns: the sessions stored for the project holding
/// `cwd`, or every project's when it names none.
fn listSessions(self: *Agent, arena: std.mem.Allocator, request: protocol.ListSessions) !protocol.SessionList {
    const db = self.options.db;
    const project_id: ?i64 = if (request.cwd) |cwd| blk: {
        const resolved = std.Io.Dir.cwd().realPathFileAlloc(self.io, cwd, arena) catch |err| switch (err) {
            error.FileNotFound => cwd,
            else => return err,
        };
        var project = try Project.detect(self.allocator, self.io, resolved);
        defer project.deinit(self.allocator);
        break :blk (try db.projectByRoot(project.root)) orelse return .{ .sessions = &.{} };
    } else null;
    const before = if (request.cursor) |cursor| try parseSessionCursor(arena, cursor, project_id) else null;
    const rows = try db.pageSessions(arena, project_id, before, listed_sessions + 1);
    const count = @min(rows.len, listed_sessions);
    const out = try arena.alloc(protocol.SessionInfo, count);
    for (rows[0..count], out) |info, *listed| listed.* = .{
        .sessionId = info.public_id,
        .cwd = info.cwd,
        .title = if (info.title.len > 0) info.title else null,
        .updatedAt = try isoTime(arena, info.updated_at),
        ._meta = .{ .synth = .{ .messages = info.messages, .updated_at = info.updated_at, .live = db.isSessionHeld(info.public_id) } },
    };
    return .{
        .sessions = out,
        .nextCursor = if (rows.len > count) try sessionCursor(arena, project_id, rows[count - 1]) else null,
    };
}

fn sessionCursor(arena: std.mem.Allocator, project_id: ?i64, row: Database.RecentSession) ![]const u8 {
    const raw = try std.fmt.allocPrint(arena, "1:{d}:{d}:{s}", .{ project_id orelse 0, row.updated_at, row.public_id });
    const encoder = std.base64.url_safe_no_pad.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(raw.len)), raw);
}

fn parseSessionCursor(arena: std.mem.Allocator, cursor: []const u8, project_id: ?i64) !?Database.SessionCursor {
    if (cursor.len > 128) return error.InvalidParams;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const raw = try arena.alloc(u8, decoder.calcSizeForSlice(cursor) catch return error.InvalidParams);
    decoder.decode(raw, cursor) catch return error.InvalidParams;
    var parts = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, parts.next() orelse "", "1")) return error.InvalidParams;
    const scope = std.fmt.parseInt(i64, parts.next() orelse "", 10) catch return error.InvalidParams;
    const updated = std.fmt.parseInt(i64, parts.next() orelse "", 10) catch return error.InvalidParams;
    const handle = parts.next() orelse return error.InvalidParams;
    if (scope != (project_id orelse 0) or handle.len == 0 or parts.next() != null) return error.InvalidParams;
    return .{ .updated_at = updated, .public_id = handle };
}

fn projectRelative(root: []const u8, path: []const u8) []const u8 {
    if (path.len > root.len and std.mem.startsWith(u8, path, root) and path[root.len] == std.fs.path.sep) return path[root.len + 1 ..];
    return path;
}

/// Milliseconds since the epoch, as ISO 8601 in UTC.
fn isoTime(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, @divFloor(ms, std.time.ms_per_s))) };
    const day = seconds.getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        day.year,
        date.month.numeric(),
        date.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        time.getSecondsIntoMinute(),
    });
}

/// Why a request failed, for the person who made it.
/// The first line of `text`, cut short enough to fit a row.
fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len];
    var end = @min(line.len, 200);
    while (end < line.len and end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownSession => "no such session",
        error.HandoffChanged => "the handoff changed; reopen it before editing or clearing",
        error.HandoffTooLong => "the handoff fields must be at most 512 bytes each",
        error.InvalidMemoryText => "memory text must be nonempty UTF-8 and at most 512 bytes",
        error.MemoryContainsSecret => "the note appears to contain a secret; nothing was saved",
        error.NoRepository => "project memory is unavailable for this checkout",
        error.InvalidHandoffMarkdown => Database.Handoff.editor_heading_hint,
        error.CheckoutUnavailable => "the session's checkout is missing or unavailable",
        error.SessionCwdUnavailable => "the session's working directory is missing or unavailable",
        error.CheckoutChanged => "the session's working directory no longer belongs to its original checkout",
        error.RelativeCwd => "cwd must be an absolute path",
        error.FileNotFound => "no such directory",
        error.NotDir => "not a directory",
        error.ModelFixed => "this provider has only the one model",
        error.UnknownModel, error.UnknownCopilotModel => "no such model from this provider",
        error.Busy => "finish the turn first",
        error.StaleRewind => "the session changed; reopen /rewind to preview it again",
        error.InvalidRewindPrompt => "that prompt is no longer available to rewind",
        error.RewindFileFailed => "not all files could be restored; conversation unchanged",
        error.HookBlocked => HooksCopy.blocked,
        error.UnknownSkill => "no such skill",
        error.UnknownConfigOption => "no such setting",
        error.ProviderFixed => "this agent's provider is fixed",
        error.UnknownProvider => "no such provider",
        error.ProviderKeyRequired => "connect this provider with an API key first",
        error.NotSignedIn => "sign in to this provider first",
        error.NoCredentialStore => "no ChatGPT credential file could be opened",
        error.UnknownServer => "no such MCP server",
        error.McpServerDisabled => "this MCP server is disabled by its definition",
        error.NoProject => "the session has no project to keep allowances for",
        error.UnknownTool => "no such tool",
        error.EmptyAllowance => "an allowance needs a pattern",
        error.UnknownAttachment => "no such attachment",
        error.UnknownImage => "no such image",
        error.NoTranscript => "that call left no transcript",
        error.StillConnecting => "still connecting - try again in a moment",
        error.NoMcpState => "nowhere to keep MCP state, so this cannot be remembered",
        error.InvalidRequest => "a request needs an id",
        error.Unreachable => "nothing could reach the session once you left: it has no socket",
        error.SessionHeld => "this session is open in another process",
        error.HostsOneSession => "this process hosts one session; attach to it with session/load",
        else => @errorName(err),
    };
}

/// A prompt waiting on the end of its turn.
const Prompting = struct {
    connection: *Connection,
    /// Owned.
    id: rpc.Id,

    fn init(allocator: std.mem.Allocator, connection: *Connection, id: rpc.Id) !Prompting {
        return .{ .connection = connection, .id = switch (id) {
            .number => id,
            .string => |text| .{ .string = try allocator.dupe(u8, text) },
        } };
    }

    fn deinit(self: *Prompting, allocator: std.mem.Allocator) void {
        if (self.id == .string) allocator.free(self.id.string);
    }
};

/// A request a tool put to a client, and the reply once it comes. The tool's
/// thread waits on it; the client's reader settles it.
const ClientCall = struct {
    connection: *Connection,
    done: std.Io.Event = .unset,
    /// Null when the client went away first.
    reply: ?*Inbound = null,
};

/// Hand `inbound` to the tool waiting on it, if it answers one. Called from
/// a connection's reader.
fn settleCall(self: *Agent, inbound: *Inbound) bool {
    const id = inbound.message.id orelse return false;
    if (id != .number) return false;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const call = self.calls.get(id.number) orelse return false;
    if (call.connection != inbound.connection) return false;
    _ = self.calls.remove(id.number);
    call.reply = inbound;
    call.done.set(self.io);
    return true;
}

/// Let go of the tools waiting on `connection`, which has gone. Called under
/// `mutex`.
fn releaseCalls(self: *Agent, connection: *Connection) void {
    var calls = self.calls.iterator();
    while (calls.next()) |entry| {
        const call = entry.value_ptr.*;
        if (call.connection != connection) continue;
        self.calls.removeByPtr(entry.key_ptr);
        call.done.set(self.io);
        calls = self.calls.iterator();
    }
}

const Offer = enum { reads_files, writes_files, terminals };

/// The first client that offers to do `offer` for the session.
fn offering(self: *Agent, comptime offer: Offer) ?*Connection {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.connections.items) |connection| {
        if (connection.finished.load(.acquire)) continue;
        if (@field(connection, @tagName(offer))) return connection;
    }
    return null;
}

/// Put `method` to `connection` from a tool's thread and wait for the reply,
/// which the caller destroys. A call given up on is taken back.
fn callClient(self: *Agent, ctx: tool.Context, connection: *Connection, method: []const u8, params: anytype) !*Inbound {
    return self.callTarget(ctx, .{ .connection = connection }, method, params);
}

const ClientTarget = union(enum) {
    connection: *Connection,
    browser: u64,
};

fn resolveTarget(self: *Agent, target: ClientTarget) ?*Connection {
    for (self.connections.items) |connection| {
        if (connection.finished.load(.acquire)) continue;
        switch (target) {
            .connection => |wanted| if (connection == wanted) return connection,
            .browser => |serial| if (connection.serial == serial) return connection,
        }
    }
    return null;
}

fn callTarget(self: *Agent, ctx: tool.Context, target: ClientTarget, method: []const u8, params: anytype) !*Inbound {
    var call: ClientCall = undefined;
    const id = blk: {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const connection = self.resolveTarget(target) orelse return error.ClientGone;
        call = .{ .connection = connection };
        const id = self.next_id;
        self.next_id += 1;
        try self.calls.put(self.allocator, id, &call);
        connection.request(.{ .number = id }, method, params);
        break :blk id;
    };
    while (true) {
        const slice: std.Io.Duration = .fromMilliseconds(@intCast(ctx.waitSliceMs(client_call_slice_ms)));
        call.done.waitTimeout(self.io, .{ .duration = .{ .raw = slice, .clock = .awake } }) catch {};
        if (call.done.isSet()) break;
        if (!ctx.shouldStop()) continue;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.calls.remove(id)) continue;
        call.connection.notify(protocol.method.cancel_request, protocol.CancelRequest{ .requestId = .{ .integer = id } });
        return error.Canceled;
    }
    const reply = call.reply orelse return error.ClientGone;
    if (reply.message.err != null) {
        reply.destroy();
        return error.ClientRefused;
    }
    return reply;
}

/// Put `method` to `connection` and wait out the reply, whatever it says:
/// tidying up, which nothing waits on the outcome of.
fn settleWith(self: *Agent, ctx: tool.Context, connection: *Connection, method: []const u8, params: anytype) void {
    const reply = self.callClient(ctx, connection, method, params) catch return;
    reply.destroy();
}

/// How long a tool waiting on a client sleeps before asking whether it has
/// been given up on.
const client_call_slice_ms: u64 = 100;

/// How long a client gets to tidy up after a call given up on: to kill and
/// let go of a terminal.
const settle_ms: i64 = 5 * std.time.ms_per_s;

/// `ctx` for tidying up once it is given up on: not to be given up on in
/// turn, but not to wait forever.
fn settle(ctx: tool.Context) tool.Context {
    var settling = ctx;
    settling.cancelled = null;
    settling.deadline_ms = tool.monotonicMilliseconds(ctx.io) + settle_ms;
    return settling;
}

/// The call a permission request is out for, and the request each client
/// was sent.
const Asked = struct {
    /// A question, rather than a call to approve.
    for_answer: bool,
    seq: u64,
    call: usize,
    requests: std.ArrayList(struct { connection: *Connection, id: i64 }) = .empty,
    /// Every client the call has been weighed for, asked or not.
    considered: std.ArrayList(*Connection) = .empty,

    fn deinit(self: *Asked, allocator: std.mem.Allocator) void {
        self.requests.deinit(allocator);
        self.considered.deinit(allocator);
    }

    fn isFor(self: *const Asked, waiting: Session.Waiting) bool {
        return self.for_answer == waiting.for_answer and self.seq == waiting.seq and self.call == waiting.call;
    }

    fn considers(self: *const Asked, connection: *Connection) bool {
        return std.mem.indexOfScalar(*Connection, self.considered.items, connection) != null;
    }

    fn find(self: *const Asked, connection: *Connection, id: rpc.Id) ?usize {
        for (self.requests.items, 0..) |out, at| {
            if (out.connection == connection and id.eql(.{ .number = out.id })) return at;
        }
        return null;
    }

    fn forget(self: *Asked, connection: *Connection) void {
        if (std.mem.indexOfScalar(*Connection, self.considered.items, connection)) |at| _ = self.considered.swapRemove(at);
        var at: usize = 0;
        while (at < self.requests.items.len) {
            if (self.requests.items[at].connection == connection) {
                _ = self.requests.swapRemove(at);
            } else at += 1;
        }
    }
};

/// A message from a client, parsed into an arena of its own so it outlives
/// the reader's buffer.
const Inbound = struct {
    arena: std.heap.ArenaAllocator,
    connection: *Connection,
    message: rpc.Message = .{},
    node: std.DoublyLinkedList.Node = .{},

    fn create(allocator: std.mem.Allocator, connection: *Connection) !*Inbound {
        const self = try allocator.create(Inbound);
        self.* = .{ .arena = .init(allocator), .connection = connection };
        return self;
    }

    fn of(node: *std.DoublyLinkedList.Node) *Inbound {
        return @fieldParentPtr("node", node);
    }

    fn destroy(self: *Inbound) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }
};

/// One client.
const Connection = struct {
    agent: *Agent,
    input: std.Io.File,
    output: std.Io.File,
    reader_thread: std.Thread = undefined,
    writer_thread: std.Thread = undefined,
    read_buffer: [64 * 1024]u8 = undefined,
    lines: rpc.LineReader,
    /// Raised once the reader is done with everything but being freed.
    finished: std.atomic.Value(bool) = .init(false),
    /// Came in on the session's socket, rather than being the client that
    /// started the agent.
    guest: bool = false,
    serial: u64 = 0,
    /// Set by `initialize`. Session's thread only.
    dialect: ?Dialect = null,
    /// Opened or loaded the session, so it can be put what the session asks.
    joined: bool = false,
    /// Said it is going on purpose.
    leaving: bool = false,
    /// Draws forms, so a question can be put to it.
    forms: bool = false,
    /// Offers its own view of files, unsaved changes and all.
    reads_files: bool = false,
    writes_files: bool = false,
    terminals: bool = false,
    browser: bool = false,
    /// Shows `notice` updates.
    notices: bool = false,
    /// Follows compactions through `compaction_update`.
    compactions: bool = false,

    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    outbox: std.ArrayList([]u8) = .empty,
    outbox_bytes: usize = 0,
    trailing_preview_status: bool = false,
    /// No more is sent: the client fell too far behind, or is going.
    closing: bool = false,

    fn create(agent: *Agent, input: std.Io.File, output: std.Io.File) !*Connection {
        const allocator = agent.allocator;
        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);
        self.* = .{ .agent = agent, .input = input, .output = output, .lines = .init(allocator) };
        errdefer self.lines.deinit();

        self.writer_thread = try std.Thread.spawn(.{}, writeLoop, .{self});
        errdefer {
            self.close();
            self.writer_thread.join();
        }
        self.reader_thread = try std.Thread.spawn(.{}, readLoop, .{self});
        return self;
    }

    /// Join both threads and free. The reader must have finished.
    fn destroy(self: *Connection) void {
        const allocator = self.agent.allocator;
        const io = self.agent.io;
        self.reader_thread.join();
        self.close();
        self.writer_thread.join();
        self.input.close(io);
        if (self.output.handle != self.input.handle) self.output.close(io);
        for (self.outbox.items) |line| allocator.free(line);
        self.outbox.deinit(allocator);
        self.lines.deinit();
        allocator.destroy(self);
    }

    /// End a socket client's connection from this side: its reader sees the
    /// end of input. Does nothing to a pipe.
    fn hangUp(self: *Connection) void {
        _ = std.posix.system.shutdown(self.input.handle, std.posix.SHUT.RD);
    }

    fn close(self: *Connection) void {
        const io = self.agent.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.closing = true;
        self.ready.signal(io);
    }

    /// Queue an encoded line. A client that has fallen too far behind is
    /// sent nothing more.
    fn push(self: *Connection, line: []const u8) void {
        self.pushLine(line, false);
    }

    fn pushLine(self: *Connection, line: []const u8, preview_status: bool) void {
        const io = self.agent.io;
        const allocator = self.agent.allocator;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closing) return;
        // Coalesce consecutive previews without moving a status ahead of any other frame.
        const previous = if (preview_status and self.trailing_preview_status) &self.outbox.items[self.outbox.items.len - 1] else null;
        const replaced_bytes = if (previous) |old| old.len else 0;
        if (self.outbox_bytes - replaced_bytes + line.len > max_outbox_bytes) return self.overflow();

        const copy = allocator.dupe(u8, line) catch return self.overflow();
        if (previous) |old| {
            allocator.free(old.*);
            old.* = copy;
        } else self.outbox.append(allocator, copy) catch {
            allocator.free(copy);
            return self.overflow();
        };
        self.trailing_preview_status = preview_status;
        self.outbox_bytes = self.outbox_bytes - replaced_bytes + copy.len;
        self.ready.signal(io);
    }

    /// Called with the mutex held.
    fn overflow(self: *Connection) void {
        self.closing = true;
        self.ready.signal(self.agent.io);
    }

    fn cutOff(self: *Connection) void {
        self.mutex.lockUncancelable(self.agent.io);
        defer self.mutex.unlock(self.agent.io);
        self.overflow();
    }

    fn reply(self: *Connection, id: rpc.Id, value: anytype) void {
        var encoded: std.Io.Writer.Allocating = .init(self.agent.allocator);
        defer encoded.deinit();
        rpc.result(&encoded.writer, id, value) catch return self.cutOff();
        self.push(encoded.written());
    }

    fn fail(self: *Connection, id: ?rpc.Id, error_code: i64, message: []const u8) void {
        var encoded: std.Io.Writer.Allocating = .init(self.agent.allocator);
        defer encoded.deinit();
        rpc.fail(&encoded.writer, id, error_code, message) catch return self.cutOff();
        self.push(encoded.written());
    }

    fn notify(self: *Connection, method: []const u8, params: anytype) void {
        var encoded: std.Io.Writer.Allocating = .init(self.agent.allocator);
        defer encoded.deinit();
        rpc.notify(&encoded.writer, method, params) catch return self.cutOff();
        self.push(encoded.written());
    }

    fn request(self: *Connection, id: rpc.Id, method: []const u8, params: anytype) void {
        var encoded: std.Io.Writer.Allocating = .init(self.agent.allocator);
        defer encoded.deinit();
        rpc.request(&encoded.writer, id, method, params) catch return self.cutOff();
        self.push(encoded.written());
    }

    fn writeLoop(self: *Connection) void {
        const io = self.agent.io;
        const allocator = self.agent.allocator;
        var buffer: [64 * 1024]u8 = undefined;
        var writer = self.output.writerStreaming(io, &buffer);
        var batch: std.ArrayList([]u8) = .empty;
        defer batch.deinit(allocator);

        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.outbox.items.len == 0 and !self.closing) self.ready.waitUncancelable(io, &self.mutex);
            if (self.outbox.items.len == 0) {
                self.mutex.unlock(io);
                return;
            }
            std.mem.swap(std.ArrayList([]u8), &batch, &self.outbox);
            self.outbox_bytes = 0;
            self.trailing_preview_status = false;
            self.mutex.unlock(io);

            defer {
                for (batch.items) |line| allocator.free(line);
                batch.clearRetainingCapacity();
            }
            for (batch.items) |line| writer.interface.writeAll(line) catch return self.cutOff();
            writer.interface.flush() catch return self.cutOff();
        }
    }

    fn readLoop(self: *Connection) void {
        defer self.agent.wake.set(self.agent.io);
        defer self.finished.store(true, .release);

        var reader = self.input.readerStreaming(self.agent.io, &self.read_buffer);
        while (true) {
            const line = (self.lines.next(&reader.interface) catch return) orelse return;
            self.take(line) catch return;
        }
    }

    fn take(self: *Connection, line: []const u8) !void {
        const inbound = try Inbound.create(self.agent.allocator, self);
        var posted = false;
        defer if (!posted) inbound.destroy();
        const arena = inbound.arena.allocator();

        inbound.message = rpc.Message.parse(arena, try arena.dupe(u8, line)) catch {
            return self.fail(null, rpc.code.parse_error, "malformed message");
        };
        const method = inbound.message.method orelse "";
        if (std.mem.eql(u8, method, synth.method.files)) return self.listFiles(inbound.message, arena);
        posted = true;
        if (inbound.message.method == null and self.agent.settleCall(inbound)) return;
        self.agent.post(inbound);
    }

    /// Answered here rather than on the session's thread: a large tree takes
    /// a while, and a turn should not wait on it.
    fn listFiles(self: *Connection, message: rpc.Message, arena: std.mem.Allocator) void {
        const id = message.id orelse return;
        const asked = rpc.parse(protocol.SessionId, arena, message.params) catch {
            return self.fail(id, rpc.code.invalid_params, "invalid params");
        };
        const root = self.agent.liveRoot(arena, asked.sessionId) catch |err| return self.fail(id, rpc.code.internal_error, describe(err));
        const files = project_files.list(arena, self.agent.io, root, .{ .directories = true }) catch |err| {
            return self.fail(id, rpc.code.internal_error, describe(err));
        };
        self.reply(id, files);
    }
};

/// The live session's project root, when `handle` names it.
fn liveRoot(self: *Agent, arena: std.mem.Allocator, handle: []const u8) ![]const u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const live = self.live orelse return error.UnknownSession;
    if (!std.mem.eql(u8, live.handle, handle)) return error.UnknownSession;
    return arena.dupe(u8, live.root);
}

/// Everything the live session owns. Touched from the session's thread only.
const Session = struct {
    agent: *Agent,
    allocator: std.mem.Allocator,
    io: std.Io,
    handle: []const u8,
    cwd: []const u8,
    mcp_auth: ?mcp.Auth = null,
    sign_in: ?*SignInTask = null,
    activate_after_sign_in: bool = true,
    sign_out: ?*SignOutTask = null,
    stack: *Stack,
    model_switch: ?ModelSwitch = null,
    rewind_generation: u64 = 0,
    /// Every message sent, by seq, with a signature of the parts of it that
    /// change after it is appended.
    sent: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// The status as last sent, encoded.
    sent_status: std.ArrayList(u8) = .empty,
    /// The request whose stream was last sent, and how far.
    stream_request: u64 = 0,
    stream_thinking: usize = 0,
    stream_text: usize = 0,
    stream_closed: bool = false,
    /// Each call as clients without synth's extension were last told it, by
    /// a signature of what can change about it.
    told_calls: std.AutoHashMapUnmanaged(Place, u64) = .empty,
    /// The terminal each call ran in, for those a client ran. Guarded by the
    /// agent's `mutex`: tools note them from their own threads.
    terminals: std.AutoHashMapUnmanaged(Place, []u8) = .empty,
    browser_client: ?u64 = null,
    /// The reply they have been streamed so far, which the message it lands
    /// as is told after.
    told_text: std.ArrayList(u8) = .empty,
    told_thinking: usize = 0,
    /// The rest of what they were last told, encoded.
    told: Told = .{},
    /// The compaction clients were told is running, and how many there have
    /// been, which names the next.
    compaction: ?u64 = null,
    compactions: u64 = 0,
    /// Every connected provider's models when last asked, for the model
    /// option a client without synth's extension picks from. Asked once one
    /// opens the session.
    offered_store: ?std.heap.ArenaAllocator = null,
    offered: []const synth.Offered = &.{},
    model_cached: [catalog.all.len]?*ModelListing = @splat(null),
    model_jobs: [catalog.all.len]?*ModelListing = @splat(null),
    model_recent: u32 = 5,

    const Place = struct { seq: u64, call: usize };

    const ModelSwitch = struct {
        arena: std.heap.ArenaAllocator,
        reply: Prompting,
        chosen: Chosen,
        effort: ?[]const u8,
        source: Hooks.ModelSwitchSource,
    };

    const Told = struct {
        plan: std.ArrayList(u8) = .empty,
        mode: std.ArrayList(u8) = .empty,
        title: std.ArrayList(u8) = .empty,
        config: std.ArrayList(u8) = .empty,
        usage: std.ArrayList(u8) = .empty,

        fn deinit(self: *Told, allocator: std.mem.Allocator) void {
            inline for (@typeInfo(Told).@"struct".field_names) |field_name| @field(self, field_name).deinit(allocator);
        }
    };

    /// The stored session `id`, or a new one, whose row is made once there is
    /// anything to keep in it, as on master.
    fn create(agent: *Agent, id: ?i64, handle: []const u8, cwd: []const u8, checkout: ?[]const u8, servers: []const mcp_tools.Server) !*Session {
        const allocator = agent.allocator;
        const io = agent.io;
        const options = agent.options;
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const owned_handle = try allocator.dupe(u8, handle);
        errdefer allocator.free(owned_handle);
        const owned_cwd = try allocator.dupe(u8, cwd);
        errdefer allocator.free(owned_cwd);
        self.* = .{ .agent = agent, .allocator = allocator, .io = io, .handle = owned_handle, .cwd = owned_cwd, .stack = undefined };

        if (options.mcp_store) |store| {
            self.mcp_auth = store.load() catch mcp.Auth.init(allocator);
        }
        errdefer if (self.mcp_auth) |*store| store.deinit();

        self.stack = try Stack.create(allocator, io, .{
            .config = options.config,
            .provider = switch (options.source) {
                .providers => |providers| providers.backend.provider(),
                .provider => |provider| provider,
            },
            .backend = switch (options.source) {
                .providers => |providers| providers.backend,
                .provider => null,
            },
            .provider_id = switch (options.source) {
                .providers => |providers| providers.active_id,
                .provider => "",
            },
            .cwd = owned_cwd,
            .expected_project_root = checkout,
            .home = options.home,
            .db = options.db,
            .mcp_auth = if (self.mcp_auth) |*store| store else null,
            .mcp_connect = .background,
            .mcp_servers = servers,
        });
        errdefer self.stack.destroy();
        self.stack.convo.max_messages = max_messages;
        if (id) |stored| {
            try self.stack.loop.resumeSession(stored, max_messages);
        } else {
            self.stack.loop.session_public_id = self.handle;
        }
        self.restoreEffort();
        self.restoreReviewModel();
        self.stack.loop.handoff = .{ .files = self.files(), .terminal = self.terminal() };
        if (options.source == .providers) {
            var arena_state: std.heap.ArenaAllocator = .init(allocator);
            defer arena_state.deinit();
            self.startListings(arena_state.allocator()) catch {};
        }
        return self;
    }

    /// File tools by way of a client that offers its view of files, else the
    /// disk.
    fn files(self: *Session) tool.Files {
        return .{ .context = self, .read = readThroughClient, .write = writeThroughClient };
    }

    fn readThroughClient(context: *anyopaque, ctx: tool.Context, path: []const u8) anyerror!?[]u8 {
        const self: *Session = @ptrCast(@alignCast(context));
        const agent = self.agent;
        const connection = agent.offering(.reads_files) orelse return null;
        const reply = try agent.callClient(ctx, connection, protocol.method.fs_read_text_file, protocol.ReadTextFile{ .sessionId = self.handle, .path = path });
        defer reply.destroy();
        const file = try rpc.parse(protocol.TextFile, reply.arena.allocator(), reply.message.result);
        return try ctx.allocator.dupe(u8, file.content);
    }

    fn writeThroughClient(context: *anyopaque, ctx: tool.Context, path: []const u8, content: []const u8) anyerror!bool {
        const self: *Session = @ptrCast(@alignCast(context));
        const agent = self.agent;
        const connection = agent.offering(.writes_files) orelse return false;
        const reply = try agent.callClient(ctx, connection, protocol.method.fs_write_text_file, protocol.WriteTextFile{ .sessionId = self.handle, .path = path, .content = content });
        reply.destroy();
        return true;
    }

    /// `bash` in a terminal a client keeps, shown in the call's card as it
    /// runs, else a shell of its own.
    fn terminal(self: *Session) tool.Terminal {
        return .{ .context = self, .run = runInTerminal };
    }

    fn runInTerminal(context: *anyopaque, ctx: tool.Context, command: []const u8) anyerror!?tool.Terminal.Ran {
        const self: *Session = @ptrCast(@alignCast(context));
        const agent = self.agent;
        const connection = agent.offering(.terminals) orelse return null;
        const created = try agent.callClient(ctx, connection, protocol.method.terminal_create, protocol.CreateTerminal{
            .sessionId = self.handle,
            .command = "bash",
            .args = &.{ "-lc", command },
            .cwd = ctx.project_root,
            .outputByteLimit = shell.output_limit.toInt().?,
        });
        defer created.destroy();
        const ref: protocol.TerminalRef = .{
            .sessionId = self.handle,
            .terminalId = (try rpc.parse(protocol.TerminalCreated, created.arena.allocator(), created.message.result)).terminalId,
        };
        const settling = settle(ctx);
        defer agent.settleWith(settling, connection, protocol.method.terminal_release, ref);
        try self.showTerminal(ctx, ref.terminalId);

        const exited = agent.callClient(ctx, connection, protocol.method.terminal_wait_for_exit, ref) catch |err| {
            agent.settleWith(settling, connection, protocol.method.terminal_kill, ref);
            return if (err == error.Canceled and ctx.outOfTime()) error.Timeout else err;
        };
        defer exited.destroy();
        const status = try rpc.parse(protocol.ExitStatus, exited.arena.allocator(), exited.message.result);

        const read = try agent.callClient(settling, connection, protocol.method.terminal_output, ref);
        defer read.destroy();
        const output = try rpc.parse(protocol.TerminalOutput, read.arena.allocator(), read.message.result);
        return .{
            .output = try ctx.allocator.dupe(u8, output.output),
            .exit_code = status.exitCode,
            .truncated = output.truncated,
        };
    }

    /// Note the terminal the call `ctx` runs in, and show it in its card.
    fn showTerminal(self: *Session, ctx: tool.Context, id: []const u8) !void {
        const agent = self.agent;
        const place: Place = .{ .seq = ctx.message_seq, .call = ctx.call_index };
        {
            const owned = try self.allocator.dupe(u8, id);
            errdefer self.allocator.free(owned);
            agent.mutex.lockUncancelable(agent.io);
            defer agent.mutex.unlock(agent.io);
            const slot = try self.terminals.getOrPut(self.allocator, place);
            if (slot.found_existing) self.allocator.free(slot.value_ptr.*);
            slot.value_ptr.* = owned;
        }
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.tell(.{ .tool_call_update = .{
            .toolCallId = try updates.toolCallId(arena, place.seq, place.call),
            .content = try updates.terminalContent(arena, id),
        } });
    }

    /// The terminal call `place` ran in, copied into `arena`.
    fn terminalOf(self: *Session, arena: std.mem.Allocator, place: Place) !?[]const u8 {
        const agent = self.agent;
        agent.mutex.lockUncancelable(agent.io);
        defer agent.mutex.unlock(agent.io);
        const id = self.terminals.get(place) orelse return null;
        return try arena.dupe(u8, id);
    }

    fn destroy(self: *Session) void {
        if (self.sign_in) |task| task.abandon();
        if (self.sign_out) |task| task.abandon();
        self.stack.loop.requestStop();
        self.stack.destroy();
        if (self.mcp_auth) |*store| store.deinit();
        self.sent.deinit(self.allocator);
        self.sent_status.deinit(self.allocator);
        self.told_calls.deinit(self.allocator);
        var terminals = self.terminals.valueIterator();
        while (terminals.next()) |id| self.allocator.free(id.*);
        self.terminals.deinit(self.allocator);
        self.told_text.deinit(self.allocator);
        self.told.deinit(self.allocator);
        self.forgetModels();
        for (self.model_jobs) |job| if (job) |listing| listing.abandon();
        for (self.model_cached) |cached| if (cached) |listing| listing.destroy();
        self.allocator.free(self.handle);
        self.allocator.free(self.cwd);
        self.allocator.destroy(self);
    }

    fn busy(self: *Session) bool {
        for (self.model_jobs) |job| if (job != null) return true;
        return self.stack.loop.isBusy() or self.stack.runner.busy() or self.sign_in != null or
            self.sign_out != null or self.stack.mcp_host.connecting();
    }

    fn pollDelay(self: *Session) ?std.Io.Duration {
        if (self.busy() or self.stack.titler.busy() or self.stack.hook_runtime.hasBackgroundWork()) return poll_interval;
        return self.stack.loop.idleHookPollDelay();
    }

    fn notice(self: *Session, severity: protocol.Severity, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(self.allocator, fmt, args) catch return;
        defer self.allocator.free(text);
        self.agent.notice(severity, text);
        self.stack.loop.notifyHook(.notice, text);
    }

    /// Advance the session, and do what a TUI's tick does for a local one:
    /// check the model once the session is open and submit input queued during
    /// the last turn.
    fn step(self: *Session) void {
        self.finishListings();
        const loop = &self.stack.loop;
        if (self.providerSource()) |providers| {
            if (providers.model_unchecked and self.model_switch == null) {
                const previous = self.allocator.dupe(u8, loop.provider.model) catch null;
                defer if (previous) |name| self.allocator.free(name);
                if (providers.checkModel()) {
                    loop.syncProvider();
                    if (previous) |name| {
                        if (!std.mem.eql(u8, name, loop.provider.model)) {
                            loop.setModel(loop.provider.model) catch {};
                            self.restoreEffort();
                            self.rememberModel();
                            self.notice(.info, "{s} no longer offers {s}; using {s}", .{ loop.provider.name, name, loop.provider.model });
                        }
                    }
                }
            }
        } else |_| {}
        _ = self.stack.runner.poll() catch |err| self.notice(.@"error", "Subagent failed: {s}", .{@errorName(err)});
        _ = loop.poll() catch |err| self.notice(.@"error", "The turn failed: {s}", .{@errorName(err)});
        self.settleModelSwitch();
        _ = self.stack.titler.poll(loop) catch |err| self.notice(.warning, "Could not name the session: {s}", .{@errorName(err)});

        if (loop.takeHookNotice()) |text| {
            defer self.allocator.free(text);
            self.agent.notice(.info, text);
        }
        self.settleSignOut();
        self.settleMcp();
        if (loop.isBusy()) return;
        self.settleSignIn();
        if (loop.takeSteering()) |taken| {
            var next = taken;
            defer next.deinit(loop.allocator);
            loop.submit(next.prompt, next.extras) catch |err| self.notice(.warning, "Could not start the next turn: {s}", .{@errorName(err)});
        }
    }

    /// Start a turn on `blocks`, or steer the one running. A prompt of
    /// `/skill args` runs that skill, and `/compact` compacts.
    fn prompt(self: *Session, arena: std.mem.Allocator, connection: *const Connection, blocks: []const std.json.Value) !void {
        var text: std.ArrayList(u8) = .empty;
        var attachments: std.ArrayList(mention.Attachment) = .empty;
        var images: std.ArrayList([]const u8) = .empty;
        for (blocks) |block| switch (protocol.Content.of(block)) {
            .text => |part| {
                if (text.items.len > 0) try text.append(arena, '\n');
                try text.appendSlice(arena, part);
            },
            .image => |data| try images.append(arena, data),
            .resource => |resource| try attachments.append(arena, .{ .path = resource.path, .content = resource.text }),
            .link => |uri| try self.follow(arena, uri, &text, &attachments, &images),
            .other => {},
        };

        const loop = &self.stack.loop;
        const client = if (connection.browser) connection.serial else null;
        if (loop.isBusy()) {
            if (client != self.browser_client) return error.Busy;
        } else {
            try self.configureBrowser(client);
        }
        if (std.mem.startsWith(u8, text.items, "/") and try self.slashCommand(arena, text.items, &attachments, images.items)) return;
        const extras: Loop.Extras = .{ .attachments = attachments.items, .images = images.items };
        if (!try loop.steer(text.items, extras)) try loop.submit(text.items, extras);
    }

    fn configureBrowser(self: *Session, client: ?u64) !void {
        if (self.browser_client == null and client != null) {
            try browser.install(&self.stack.registry, self, runBrowser);
            errdefer browser.remove(&self.stack.registry);
            try self.stack.loop.refreshTools();
        } else if (self.browser_client != null and client == null) {
            browser.remove(&self.stack.registry);
            errdefer browser.install(&self.stack.registry, self, runBrowser) catch {};
            try self.stack.loop.refreshTools();
        }
        self.browser_client = client;
    }

    fn runBrowser(ctx: tool.Context, operation: browser.Operation, arguments: std.json.Value) !tool.Output {
        const self: *Session = @ptrCast(@alignCast(ctx.userdata.?));
        const serial = self.browser_client orelse return error.ClientGone;
        const reply = self.agent.callTarget(ctx, .{ .browser = serial }, synth.method.browser, .{
            .sessionId = self.handle,
            .operation = operation,
            .arguments = arguments,
        }) catch |err| switch (err) {
            error.ClientGone => return tool.Output.err(try ctx.allocator.dupe(u8, "The Synth Desktop browser is disconnected.")),
            error.Canceled => return if (ctx.outOfTime()) error.Timeout else error.Canceled,
            else => return err,
        };
        defer reply.destroy();
        const result = try rpc.parse(browser.Result, reply.arena.allocator(), reply.message.result);
        const content = try ctx.allocator.dupe(u8, result.content);
        return .{ .content = content, .is_error = result.isError };
    }

    const DirectoryAction = enum { change, add };

    fn applyDirectory(self: *Session, action: DirectoryAction, path: []const u8, source: synth.Directory.Source, from_slash: bool) !void {
        const loop = &self.stack.loop;
        const applied = switch (action) {
            .change => loop.changeDirectory(path),
            .add => loop.addDirectory(path, @tagName(source)),
        };
        applied catch |err| {
            const verb = if (action == .change) "change directory to" else "add directory";
            const text = std.fmt.allocPrint(self.allocator, "Cannot {s} {s}: {s}", .{ verb, path, paths.directoryError(err) }) catch return err;
            defer self.allocator.free(text);
            self.agent.notice(.warning, text);
            if (from_slash) loop.notifyHook(.notice, text);
            return err;
        };
    }

    fn slashCommand(self: *Session, arena: std.mem.Allocator, line: []const u8, attachments: *std.ArrayList(mention.Attachment), images: []const []const u8) !bool {
        const split = std.mem.indexOfAny(u8, line, SlashCommand.whitespace) orelse line.len;
        const name = line[0..split];
        const arguments = std.mem.trim(u8, line[split..], SlashCommand.whitespace);
        const loop = &self.stack.loop;
        if (std.mem.eql(u8, name, "/" ++ SlashCommand.cd)) {
            if (arguments.len == 0) {
                self.notice(.info, "{s}", .{loop.workingDirectory()});
                return true;
            }
            self.applyDirectory(.change, arguments, .slash_command, true) catch return true;
            self.notice(.info, "Working directory: {s}", .{loop.workingDirectory()});
        } else if (std.mem.eql(u8, name, "/" ++ SlashCommand.add_dir)) {
            self.applyDirectory(.add, arguments, .slash_command, true) catch return true;
            self.notice(.info, "Directory added to this session", .{});
        } else if (skill.findIn(self.stack.skills.skills, skill.idOf(name))) |found| {
            if (loop.isBusy()) return error.Busy;
            const expanded = try skill_tool.render(arena, found);
            try attachments.append(arena, .{ .path = try std.fs.path.join(arena, &.{ found.dir, skill.file_name }), .content = expanded });
            try loop.submit(line, .{ .attachments = attachments.items, .images = images, .command_name = found.id, .command_args = arguments, .expanded_prompt = expanded });
        } else if (std.mem.eql(u8, name, "/" ++ SlashCommand.hooks)) {
            const command = try HookStore.parseCommand(line);
            const report = try self.stack.manageHooks(arena, command.action, command.id);
            self.agent.notice(.info, report);
        } else if (std.mem.eql(u8, name, "/" ++ SlashCommand.compact) and arguments.len == 0) {
            if (loop.isBusy()) return error.Busy;
            try loop.compact();
        } else return false;
        return true;
    }

    /// A linked file in the project, attached as a mention of it would be.
    /// Anything else is named in the text, for the model to see.
    fn follow(
        self: *Session,
        arena: std.mem.Allocator,
        uri: []const u8,
        text: *std.ArrayList(u8),
        attachments: *std.ArrayList(mention.Attachment),
        images: *std.ArrayList([]const u8),
    ) !void {
        const root = self.stack.project.root;
        if (try protocol.filePath(arena, uri)) |path| {
            if (try mention.readPath(arena, self.agent.io, root, path)) |entry| return switch (entry) {
                .image => |data| images.append(arena, data),
                .text => |content| attachments.append(arena, .{ .path = projectRelative(root, path), .content = content }),
            };
        }
        if (text.items.len > 0) try text.append(arena, '\n');
        try text.appendSlice(arena, uri);
    }

    const Waiting = struct { for_answer: bool, seq: u64, call: usize, tool: *const Conversation.ToolCall };

    /// The call waiting on a decision, or the question waiting on an answer.
    fn waitingCall(self: *Session) ?Waiting {
        const loop = &self.stack.loop;
        const seq = loop.pending_seq orelse return null;
        const msg = self.held(seq) orelse return null;
        switch (loop.state) {
            .awaiting_approval => {
                const call = loop.firstPending() orelse return null;
                if (call >= msg.tool_calls.len) return null;
                return .{ .for_answer = false, .seq = seq, .call = call, .tool = &msg.tool_calls[call] };
            },
            .awaiting_answer => {
                const asking = loop.pendingQuestion() orelse return null;
                for (msg.tool_calls, 0..) |*call, index| {
                    if (call == asking) return .{ .for_answer = true, .seq = seq, .call = index, .tool = call };
                }
                return null;
            },
            else => return null,
        }
    }

    fn modes(self: *Session) protocol.Modes {
        return .{ .currentModeId = self.stack.loop.agent.id, .availableModes = &mode_list };
    }

    const mode_list = blk: {
        var out: [agents.all.len]protocol.Mode = undefined;
        for (agents.all, &out) |agent, *mode| mode.* = .{ .id = agent.id, .name = agent.label, .description = agent.description };
        break :blk out;
    };

    /// The model, and its reasoning effort where it offers a choice. The other
    /// models are listed once `welcome` has asked the providers for them.
    fn configOptions(self: *Session, arena: std.mem.Allocator) ![]const protocol.ConfigOption {
        const provider = self.stack.loop.provider;
        var out: std.ArrayList(protocol.ConfigOption) = .empty;
        try out.append(arena, try self.modelOption(arena));

        const levels = provider.effortsFor(provider.model).levels;
        if (levels.len > 0) {
            const efforts = try arena.alloc(protocol.ConfigValue, levels.len);
            for (levels, efforts) |level, *value| value.* = .{ .value = level, .name = level };
            try out.append(arena, .{ .id = protocol.config_effort, .name = "Effort", .category = "thought_level", .currentValue = provider.effort, .options = efforts });
        }
        return out.items;
    }

    /// The models to pick from: under a header per provider, valued as
    /// `modelValue` names them, when the session can change provider; else
    /// a plain list. The model in use is always among them.
    fn modelOption(self: *Session, arena: std.mem.Allocator) !protocol.ConfigOption {
        const model = self.stack.loop.provider.model;
        const provider_id = self.providerId();
        var offered: std.ArrayList(synth.Offered) = .empty;
        if (model.len > 0 and !offers(self.offered, provider_id, model)) {
            try offered.append(arena, .{ .name = model, .provider = catalog.findOrDefault(provider_id).label, .provider_id = provider_id });
        }
        try offered.appendSlice(arena, self.offered);
        const current = try modelValue(arena, provider_id, model);

        if (self.agent.options.source != .providers) {
            const values = try arena.alloc(protocol.ConfigValue, offered.items.len);
            for (offered.items, values) |entry, *value| value.* = .{ .value = entry.name, .name = entry.name };
            return .{ .id = protocol.config_model, .name = "Model", .category = "model", .currentValue = current, .options = values };
        }

        var groups: std.ArrayList(protocol.ConfigValue) = .empty;
        for (offered.items, 0..) |entry, at| {
            if (seen(offered.items[0..at], entry.provider_id)) continue;
            var values: std.ArrayList(protocol.ConfigValue) = .empty;
            for (offered.items[at..]) |same| {
                if (!std.mem.eql(u8, same.provider_id, entry.provider_id)) continue;
                try values.append(arena, .{ .value = try modelValue(arena, same.provider_id, same.name), .name = same.name });
            }
            try groups.append(arena, .{ .group = entry.provider_id, .name = entry.provider, .options = values.items });
        }
        return .{ .id = protocol.config_model, .name = "Model", .category = "model", .currentValue = current, .options = groups.items };
    }

    fn setConfigOption(self: *Session, request: protocol.SetConfigOption, connection: *Connection, id: rpc.Id, arena: std.mem.Allocator) !void {
        const loop = &self.stack.loop;
        if (std.mem.eql(u8, request.configId, protocol.config_effort)) {
            if (loop.isBusy()) return error.Busy;
            try self.chooseEffort(request.value);
            return connection.reply(id, protocol.ConfigOptions{ .configOptions = try self.configOptions(arena) });
        }
        if (!std.mem.eql(u8, request.configId, protocol.config_model)) return error.UnknownConfigOption;

        const extra: synth.SetModel = if (request._meta) |meta| meta.synth orelse .{} else .{};
        const by_editor = request._meta == null and self.agent.options.source == .providers;
        const chosen: Chosen = if (by_editor) chosenModel(request.value) else .{ .provider = extra.provider, .model = request.value };
        const source: Hooks.ModelSwitchSource = if (by_editor) .sdk else .picker;
        var owned: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer owned.deinit();
        const a = owned.allocator();
        const reply = try Prompting.init(a, connection, id);
        const target: Chosen = .{
            .provider = if (chosen.provider) |provider| try a.dupe(u8, provider) else null,
            .model = try a.dupe(u8, chosen.model),
        };
        const effort = if (extra.effort) |level| try a.dupe(u8, level) else null;
        if (try loop.beginModelSwitch(target.model, source)) {
            self.model_switch = .{ .arena = owned, .reply = reply, .chosen = target, .effort = effort, .source = source };
            return;
        }
        try self.applyModelSwitch(chosen, extra.effort, source);
        connection.reply(id, protocol.ConfigOptions{ .configOptions = try self.configOptions(arena) });
        owned.deinit();
    }

    fn cancelModelSwitch(self: *Session) void {
        var waiting = self.model_switch orelse return;
        self.model_switch = null;
        self.stack.loop.cancel() catch {};
        waiting.arena.deinit();
    }

    fn settleModelSwitch(self: *Session) void {
        var waiting = self.model_switch orelse return;
        const result = self.stack.loop.pollModelSwitch();
        if (result) |ready| {
            if (!ready) return;
        } else |_| {}
        self.model_switch = null;
        defer waiting.arena.deinit();
        const connection = waiting.reply.connection;
        const id = waiting.reply.id;
        const options = self.finishModelSwitch(&waiting, result) catch |err| {
            if (err == error.Canceled) return connection.fail(id, rpc.code.request_cancelled, "cancelled");
            return connection.fail(id, rpc.code.internal_error, describe(err));
        };
        connection.reply(id, protocol.ConfigOptions{ .configOptions = options });
    }

    fn finishModelSwitch(self: *Session, waiting: *ModelSwitch, result: anyerror!bool) ![]const protocol.ConfigOption {
        _ = try result;
        try self.applyModelSwitch(waiting.chosen, waiting.effort, waiting.source);
        return self.configOptions(waiting.arena.allocator());
    }

    fn applyModelSwitch(self: *Session, chosen: Chosen, effort: ?[]const u8, source: Hooks.ModelSwitchSource) !void {
        const loop = &self.stack.loop;
        const provider_id = self.providerId();
        const switching = if (chosen.provider) |wanted| !std.mem.eql(u8, wanted, provider_id) else false;
        if (switching) {
            const entry = catalog.find(chosen.provider.?) orelse return error.UnknownProvider;
            try self.useProvider(entry, null, null, .{ .select = chosen.model });
            try loop.trackModel(source);
        } else {
            try loop.commitModelSwitch(chosen.model, source);
        }
        self.rememberModel();
        if (effort) |level| try self.chooseEffort(level) else self.restoreEffort();
        if (switching) self.announceProvider();
    }

    /// Catalog id of the provider the session answers through, which the
    /// effort chosen for each of its models is remembered under.
    fn providerId(self: *Session) []const u8 {
        return switch (self.agent.options.source) {
            .providers => |providers| providers.active_id,
            .provider => "",
        };
    }

    fn providerSource(self: *Session) !*Providers {
        return switch (self.agent.options.source) {
            .providers => |providers| providers,
            .provider => error.ProviderFixed,
        };
    }

    /// Send whatever changed since the last call: new and changed messages,
    /// the streaming request, and the status. With `send` false, only note
    /// it as sent, for a snapshot about to carry it.
    fn publish(self: *Session, arena: std.mem.Allocator, send: bool) !void {
        try self.agent.shareDirectory(self.stack.loop.workingDirectory());
        const convo = &self.stack.convo;
        for (convo.messages.items) |*msg| {
            const mark = signature(msg);
            const entry = try self.sent.getOrPut(self.allocator, msg.seq);
            if (entry.found_existing and entry.value_ptr.* == mark) continue;
            if (send) {
                const params: synth.Appended = .{ .sessionId = self.handle, .message = try synth.Message.from(arena, msg) };
                self.agent.notifyAll(.synth, if (entry.found_existing) synth.method.updated else synth.method.appended, params);
            }
            entry.value_ptr.* = mark;
            try self.tellMessage(arena, msg, !entry.found_existing, send);
        }
        if (self.sent.count() > convo.messages.items.len) try self.forgetTrimmed(arena);

        self.tellCompaction(arena, send);
        try self.publishStream(arena, send);
        try self.tellState(arena, send);

        const status = try self.currentStatus(arena);
        var encoded: std.Io.Writer.Allocating = .init(arena);
        try rpc.notify(&encoded.writer, synth.method.status, synth.StatusUpdate{ .sessionId = self.handle, .status = status });
        if (!std.mem.eql(u8, encoded.written(), self.sent_status.items)) {
            if (send) self.agent.broadcastLine(.synth, encoded.written(), status.tool_previews != null);
            self.sent_status.clearRetainingCapacity();
            try self.sent_status.appendSlice(self.allocator, encoded.written());
        }
    }

    fn forgetTrimmed(self: *Session, arena: std.mem.Allocator) !void {
        const first = self.stack.convo.firstSeq() orelse std.math.maxInt(u64);
        var trimmed: std.ArrayList(u64) = .empty;
        var it = self.sent.keyIterator();
        while (it.next()) |seq| {
            if (seq.* < first) try trimmed.append(arena, seq.*);
        }
        for (trimmed.items) |seq| _ = self.sent.remove(seq);

        var gone: std.ArrayList(Place) = .empty;
        var places = self.told_calls.keyIterator();
        while (places.next()) |place| {
            if (place.seq < first) try gone.append(arena, place.*);
        }
        for (gone.items) |place| _ = self.told_calls.remove(place);
    }

    fn publishStream(self: *Session, arena: std.mem.Allocator, send: bool) !void {
        const loop = &self.stack.loop;
        const request = loop.request orelse return;
        if (loop.requests_started != self.stream_request) {
            self.stream_request = loop.requests_started;
            self.stream_thinking = 0;
            self.stream_text = 0;
            self.stream_closed = false;
            self.told_text.clearRetainingCapacity();
            self.told_thinking = 0;
        }
        const thinking = try request.thoughts.copyRange(arena, self.stream_thinking, null);
        const text = try request.content.copyRange(arena, self.stream_text, null);
        const closed = request.thoughts.isClosed();
        if (thinking.len == 0 and text.len == 0 and closed == self.stream_closed) return;

        if (!loop.compacting) {
            if (send and thinking.len > 0) self.tell(.{ .agent_thought_chunk = .{ .content = .{ .text = thinking } } });
            if (send and text.len > 0) self.tell(.{ .agent_message_chunk = .{ .content = .{ .text = text } } });
            self.told_thinking += thinking.len;
            try self.told_text.appendSlice(self.allocator, text);
        }

        if (send) self.agent.notifyAll(.synth, synth.method.stream, synth.StreamUpdate{ .sessionId = self.handle, .stream = .{
            .request = self.stream_request,
            .thinking = thinking,
            .text = text,
            .closed = closed,
        } });
        self.stream_thinking += thinking.len;
        self.stream_text += text.len;
        self.stream_closed = closed;
    }

    fn tell(self: *Session, update: protocol.Update) void {
        self.tellTo(.standard, update);
    }

    fn tellTo(self: *Session, audience: Audience, update: protocol.Update) void {
        self.agent.notifyAll(audience, protocol.method.session_update, protocol.Notification{ .sessionId = self.handle, .update = update });
    }

    /// What a client without synth's extension is told once it has the
    /// session: its commands, and the models it can pick from. Asking the
    /// provider is a round trip, made after the reply rather than before.
    fn welcome(self: *Session, arena: std.mem.Allocator, connection: *Connection) !void {
        if (connection.dialect != .standard) return;
        try self.tellCommands(arena, connection);
        if (self.offered_store == null) {
            self.offered_store = .init(self.allocator);
            self.offered = self.offeredModels(self.offered_store.?.allocator()) catch {
                self.forgetModels();
                return;
            };
        }
        try self.tellState(arena, true);
    }

    fn forgetModels(self: *Session) void {
        if (self.offered_store) |*store| store.deinit();
        self.offered_store = null;
        self.offered = &.{};
    }

    /// What a client without synth's extension can type as `/name`: the
    /// skills, and compacting.
    fn tellCommands(self: *Session, arena: std.mem.Allocator, connection: *Connection) !void {
        const skills = self.stack.skills.skills;
        const commands = try arena.alloc(protocol.Command, skills.len + 4);
        commands[0] = .{ .name = SlashCommand.compact, .description = "Summarise the conversation so far to free up context" };
        commands[1] = .{ .name = SlashCommand.hooks, .description = "Review, trust and control lifecycle hooks", .input = .{ .hint = "[list|review|trust|revoke|enable|disable] [id]" } };
        commands[2] = .{ .name = SlashCommand.cd, .description = "Change the session working directory", .input = .{ .hint = "[path]" } };
        commands[3] = .{ .name = SlashCommand.add_dir, .description = "Add a permitted directory to this session", .input = .{ .hint = "path" } };
        for (skills, commands[4..]) |found, *command| command.* = .{
            .name = found.id,
            .description = if (found.description.len > 0) found.description else found.name,
            .input = .{ .hint = "what to do, if anything" },
        };
        connection.notify(protocol.method.session_update, protocol.Notification{ .sessionId = self.handle, .update = .{
            .available_commands_update = .{ .availableCommands = commands },
        } });
    }

    /// A compaction as it starts and as it ends. One that finishes between
    /// two looks is told only finished.
    fn tellCompaction(self: *Session, arena: std.mem.Allocator, send: bool) void {
        const loop = &self.stack.loop;
        if (loop.compacting) {
            if (self.compaction != null) return;
            self.compactions += 1;
            self.compaction = self.compactions;
            if (send) self.tellCompactionStatus(arena, self.compactions, .in_progress, null);
            return;
        }
        const running = self.compaction orelse return;
        self.compaction = null;
        if (send) self.tellCompactionStatus(arena, running, if (loop.outcome == .cancelled) .cancelled else .failed, null);
    }

    fn tellCompacted(self: *Session, arena: std.mem.Allocator, summary: []const u8) void {
        const id = self.compaction orelse blk: {
            self.compactions += 1;
            break :blk self.compactions;
        };
        self.compaction = null;
        self.tellCompactionStatus(arena, id, .completed, &.{.{ .text = summary }});
    }

    fn tellCompactionStatus(self: *Session, arena: std.mem.Allocator, id: u64, status: protocol.CompactionStatus, summary: ?[]const protocol.Text) void {
        const name = std.fmt.allocPrint(arena, "compaction-{d}", .{id}) catch return;
        self.tellTo(.compactions, .{ .compaction_update = .{ .compactionId = name, .status = status, .summary = summary } });
    }

    /// Tell clients without synth's extension what changed in `msg`: the
    /// part of a reply its stream did not carry, and its calls.
    fn tellMessage(self: *Session, arena: std.mem.Allocator, msg: *const Conversation.Message, appended: bool, send: bool) !void {
        if (appended and msg.role == .system and send) self.tellCompacted(arena, msg.text);
        if (appended and msg.role == .assistant) {
            if (send) self.tellRest(msg);
            self.told_text.clearRetainingCapacity();
            self.told_thinking = 0;
        }
        for (msg.tool_calls, 0..) |*call, index| {
            const mark = callSignature(call);
            const entry = try self.told_calls.getOrPut(self.allocator, .{ .seq = msg.seq, .call = index });
            if (entry.found_existing and entry.value_ptr.* == mark) continue;
            entry.value_ptr.* = mark;
            if (!send) continue;
            var told = try updates.toolCall(arena, self.stack.project.root, msg.seq, index, call);
            if (try self.terminalOf(arena, .{ .seq = msg.seq, .call = index })) |id| told.content = try updates.terminalContent(arena, id);
            self.tell(if (entry.found_existing) .{ .tool_call_update = told } else .{ .tool_call = told });
        }
    }

    /// A reply's stream ends when its request does, which can be between two
    /// polls, so the tail is told from the message. A failed request lands as
    /// text of its own rather than the reply streamed.
    fn tellRest(self: *Session, msg: *const Conversation.Message) void {
        if (msg.thinking) |thinking| {
            if (thinking.len > self.told_thinking) self.tell(.{ .agent_thought_chunk = .{ .content = .{ .text = thinking[self.told_thinking..] } } });
        }
        const streamed = self.told_text.items;
        const visible = msg.displayedText();
        const rest = if (std.mem.startsWith(u8, visible, streamed)) visible[streamed.len..] else visible;
        if (rest.len > 0) self.tell(.{ .agent_message_chunk = .{ .content = .{ .text = rest } } });
    }

    /// Tell clients without synth's extension the plan, agent, title, model
    /// and context use, when they change.
    fn tellState(self: *Session, arena: std.mem.Allocator, send: bool) !void {
        const loop = &self.stack.loop;
        try self.tellChanged(arena, &self.told.plan, .{ .plan = .{ .entries = try updates.plan(arena, loop.todos.items.items) } }, send);
        try self.tellChanged(arena, &self.told.mode, .{ .current_mode_update = .{ .currentModeId = loop.agent.id } }, send);
        try self.tellChanged(arena, &self.told.title, .{ .session_info_update = .{ .title = if (loop.title().len > 0) loop.title() else null } }, send);
        try self.tellChanged(arena, &self.told.config, .{ .config_option_update = .{ .configOptions = try self.configOptions(arena) } }, send);
        if (loop.provider.context_limit > 0) {
            try self.tellChanged(arena, &self.told.usage, .{ .usage_update = .{ .used = loop.usage.context_tokens, .size = loop.provider.context_limit } }, send);
        }
    }

    fn tellChanged(self: *Session, arena: std.mem.Allocator, last: *std.ArrayList(u8), update: protocol.Update, send: bool) !void {
        var encoded: std.Io.Writer.Allocating = .init(arena);
        try rpc.notify(&encoded.writer, protocol.method.session_update, protocol.Notification{ .sessionId = self.handle, .update = update });
        if (std.mem.eql(u8, encoded.written(), last.items)) return;
        if (send) self.agent.broadcast(.standard, encoded.written());
        last.clearRetainingCapacity();
        try last.appendSlice(self.allocator, encoded.written());
    }

    /// The transcript from the start, for a client without synth's extension
    /// loading the session.
    fn replay(self: *Session, arena: std.mem.Allocator, connection: *Connection) !void {
        const loop = &self.stack.loop;
        var told: std.ArrayList(protocol.Update) = .empty;
        try told.appendSlice(arena, try updates.replay(arena, self.stack.project.root, self.stack.convo.messages.items));
        if (loop.title().len > 0) try told.append(arena, .{ .session_info_update = .{ .title = loop.title() } });
        if (loop.todos.items.items.len > 0) try told.append(arena, .{ .plan = .{ .entries = try updates.plan(arena, loop.todos.items.items) } });
        for (told.items) |update| {
            connection.notify(protocol.method.session_update, protocol.Notification{ .sessionId = self.handle, .update = update });
        }
    }

    /// Everything a synth client needs to draw the session, cut at the point
    /// the events after it start from.
    fn snapshot(self: *Session, arena: std.mem.Allocator) !synth.Snapshot {
        const messages = self.stack.convo.messages.items;
        const wired = try arena.alloc(synth.Message, messages.len);
        for (messages, wired) |*msg, *out| out.* = try synth.Message.from(arena, msg);

        const loop = &self.stack.loop;
        const stream: ?synth.Stream = if (loop.request) |request| .{
            .request = self.stream_request,
            .thinking = try request.thoughts.copyRange(arena, 0, self.stream_thinking),
            .text = try request.content.copyRange(arena, 0, self.stream_text),
            .closed = self.stream_closed,
        } else null;

        const skills = try arena.alloc(synth.Skill, self.stack.skills.skills.len);
        for (self.stack.skills.skills, skills) |found, *out| out.* = .{
            .id = found.id,
            .name = found.name,
            .description = found.description,
            .dir = found.dir,
        };

        return .{
            .sessionId = self.handle,
            .status = try self.currentStatus(arena),
            .messages = wired,
            .dropped = self.stack.convo.dropped,
            .stream = stream,
            .skills = .{ .found = skills, .looked_in = self.stack.skills.paths },
        };
    }

    fn currentStatus(self: *Session, arena: std.mem.Allocator) !synth.Status {
        const loop = &self.stack.loop;
        const pending_call = loop.firstPending();

        var notes: []const []const u8 = &.{};
        if (loop.pending_seq) |seq| {
            const texts = try arena.alloc([]const u8, loop.notes.len);
            for (texts, 0..) |*text, index| text.* = loop.toolNote(seq, index) orelse "";
            notes = texts;
        }
        const steering = try arena.alloc([]const u8, loop.pendingSteering().len);
        for (loop.pendingSteering(), steering) |submission, *text| text.* = submission.prompt;

        return .{
            .state = loop.state,
            .label = loop.label(),
            .title = loop.title(),
            .handle = self.handle,
            .root = self.cwd,
            .cwd = loop.workingDirectory(),
            .additional_roots = loop.additional_roots.items,
            .project = self.stack.project.root,
            .branch = self.stack.project.branch orelse "",
            .agent = loop.agent.id,
            .model = loop.provider.model,
            .provider = loop.provider.name,
            .provider_id = self.providerId(),
            .provider_missing = if (self.providerSource()) |providers| providers.isMissing() else |_| false,
            .sign_in = if (self.sign_in) |task| blk: {
                const status = task.status();
                break :blk .{ .url = status.url, .port = status.port, .user_code = status.user_code };
            } else null,
            .chatgpt_signed_in = self.chatgptSignedIn(),
            .signing_out = self.sign_out != null,
            .context_limit = loop.provider.context_limit,
            .vision = loop.provider.vision,
            .switchable = loop.provider.switchable(),
            .effort = loop.provider.effort,
            .efforts = loop.provider.effortsFor(loop.provider.model).levels,
            .review_model = loop.reviewModel(),
            .usage = loop.usage,
            .todos = loop.todos.items.items,
            .mcp = try self.stack.mcp_host.statuses(arena),
            .pending_seq = loop.pending_seq,
            .pending_call = if (pending_call) |index| @intCast(index) else null,
            .pending_description = self.pendingDescription(),
            .pending_proposals = try self.pendingProposals(arena),
            .approval_mode = loop.approvals,
            .notes = notes,
            .tool_previews = try loop.toolPreviews(arena),
            .steering = steering,
            .outcome = loop.outcome,
            .request = if (loop.request != null) loop.requests_started else null,
            .finished = loop.finished,
        };
    }

    fn chatgptSignedIn(self: *Session) bool {
        const providers = self.providerSource() catch return false;
        const store = providers.chatgpt orelse return false;
        return store.isSignedIn();
    }

    fn pendingDescription(self: *Session) []const u8 {
        const waiting = self.pendingTool() orelse return "";
        const definition = self.stack.registry.get(waiting.name) orelse return "";
        return definition.description;
    }

    fn pendingProposals(self: *Session, arena: std.mem.Allocator) ![]const Loop.Proposal {
        const loop = &self.stack.loop;
        if (loop.state != .awaiting_approval) return &.{};
        const call = loop.pendingCall() orelse return &.{};
        return loop.proposals(arena, call);
    }

    fn pendingTool(self: *Session) ?*const Conversation.ToolCall {
        const loop = &self.stack.loop;
        const index = loop.firstPending() orelse return null;
        const seq = loop.pending_seq orelse return null;
        const msg = self.held(seq) orelse return null;
        if (index >= msg.tool_calls.len) return null;
        return &msg.tool_calls[index];
    }

    fn loadToolResult(self: *Session, arena: std.mem.Allocator, seq: u64, index: u32) ![]const u8 {
        if (self.held(seq)) |msg| {
            if (index >= msg.tool_calls.len) return error.UnknownToolCall;
            const call = msg.tool_calls[index];
            if (call.result) |result| {
                if (result.len >= call.result_bytes) return result;
            }
        }
        const session_id = self.stack.loop.session_id orelse return error.UnknownMessage;
        return try self.agent.options.db.loadToolResult(arena, session_id, @intCast(seq), index) orelse error.UnknownToolCall;
    }

    fn loadImage(self: *Session, arena: std.mem.Allocator, seq: u64, index: u32) ![]const u8 {
        if (self.held(seq)) |msg| {
            if (index < msg.images.len) return msg.images[index];
        }
        if (seq > std.math.maxInt(i64)) return error.UnknownImage;
        const session_id = self.stack.loop.session_id orelse return error.UnknownImage;
        return try self.agent.options.db.loadImage(arena, session_id, @intCast(seq), index) orelse error.UnknownImage;
    }

    fn loadAttachment(self: *Session, arena: std.mem.Allocator, seq: u64, index: u32) ![]const u8 {
        if (self.held(seq)) |msg| {
            if (index >= msg.attachments.len) return error.UnknownAttachment;
            if (!msg.attachments[index].shortened()) return msg.attachments[index].content;
        }
        const session_id = self.stack.loop.session_id orelse return error.UnknownMessage;
        return try self.agent.options.db.loadAttachment(arena, session_id, @intCast(seq), index) orelse error.UnknownAttachment;
    }

    fn loadThinking(self: *Session, arena: std.mem.Allocator, seq: u64) ![]const u8 {
        if (self.held(seq)) |msg| {
            if (msg.thinking) |text| {
                if (text.len >= msg.thinking_bytes) return text;
            }
        }
        const session_id = self.stack.loop.session_id orelse return error.UnknownMessage;
        return try self.agent.options.db.loadThinking(arena, session_id, @intCast(seq)) orelse "";
    }

    fn loadHistory(self: *Session, arena: std.mem.Allocator, before_seq: u64, limit: u32) ![]const synth.Message {
        const session_id = self.stack.loop.session_id orelse return &.{};
        const loaded = try self.agent.options.db.loadMessages(arena, session_id, @intCast(before_seq), limit);
        std.mem.reverse(Conversation.Message, loaded);
        const out = try arena.alloc(synth.Message, loaded.len);
        for (loaded, out) |*msg, *wired| wired.* = try synth.Message.from(arena, msg);
        return out;
    }

    fn connectProvider(self: *Session, request: synth.ConnectProvider) !void {
        const providers = try self.providerSource();
        if (providers.model_policy.restrict_routes) return error.ModelRouteDenied;
        if (self.stack.loop.isBusy()) return error.Busy;
        const entry = catalog.find(request.provider) orelse return error.UnknownProvider;
        const active = std.mem.eql(u8, entry.id, providers.active_id) and !providers.isMissing();
        const activate = request.activate or active or providers.isMissing();
        if (entry.key == .oauth and !entry.ready(providers.auth, providers.chatgpt)) {
            if (self.sign_in != null) return;
            self.activate_after_sign_in = activate;
            return self.beginSignIn(providers, entry.id);
        }
        const model = self.stack.loop.provider.model;
        const keep_model = active and !request.activate and model.len != 0;
        try self.configureProvider(entry, request.host, request.key, activate, if (keep_model) .{ .keep = model } else .automatic);
    }

    fn configureProvider(
        self: *Session,
        entry: catalog.Entry,
        host: ?[]const u8,
        key: ?[]const u8,
        activate: bool,
        model: Providers.ModelSelection,
    ) !void {
        if (activate) {
            try self.useProvider(entry, host, key, model);
            self.announceProvider();
        } else {
            const providers = try self.providerSource();
            try providers.saveCredential(entry, key);
            if (entry.host_editable) if (host) |endpoint| try self.agent.options.db.setProviderHost(entry.id, endpoint);
        }
        self.refreshListings();
    }

    /// Point the session at a provider, at `host` or the one it was last
    /// reached at, and remember it as the choice for sessions to come.
    fn useProvider(
        self: *Session,
        entry: catalog.Entry,
        at: ?[]const u8,
        key: ?[]const u8,
        model: Providers.ModelSelection,
    ) !void {
        const providers = try self.providerSource();
        const db = self.agent.options.db;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const where = at orelse try providers.endpoint(arena_state.allocator(), db, entry);

        const loop = &self.stack.loop;
        loop.provider = try providers.connect(entry, where, key, model);
        loop.backend = providers.backend;
        self.stack.runner.backend = providers.backend;
        self.stack.titler.backend = providers.backend;
        try loop.setModel(loop.provider.model);
        if (entry.host_editable) if (at) |host| {
            db.setProviderHost(entry.id, host) catch |err| self.notice(.warning, "Could not remember the host: {s}", .{@errorName(err)});
        };
        db.setActiveProvider(entry.id) catch |err| self.notice(.warning, "Could not remember the provider: {s}", .{@errorName(err)});
        self.restoreEffort();
        self.restoreReviewModel();
    }

    fn announceProvider(self: *Session) void {
        const providers = self.providerSource() catch return;
        const entry = catalog.findOrDefault(providers.active_id);
        const model = self.stack.loop.provider.model;
        if (entry.key == .oauth) return self.notice(.info, "Connected to your {s}, running {s}.", .{ entry.label, model });
        self.notice(.info, "Connected {s} at {s}, running {s}.", .{ entry.label, providers.backend.currentHost(), model });
    }

    fn beginSignIn(self: *Session, providers: *Providers, id: []const u8) !void {
        if (self.sign_in != null) return;
        self.sign_in = SignInTask.start(self.allocator, self.io, id, providers.chatgpt) catch |err| {
            return self.notice(.warning, "{s}", .{SignInTask.explain(err)});
        };
    }

    /// Once the browser has come back, between turns: connect, or say why not.
    fn settleSignIn(self: *Session) void {
        const task = self.sign_in orelse return;
        if (!task.isFinished()) return;
        self.sign_in = null;
        const entry = catalog.find(task.id).?;
        const token = task.finish(self.allocator) catch |err| return self.notice(.warning, "{s}", .{SignInTask.explain(err)});
        defer if (token) |value| self.allocator.free(value);
        self.configureProvider(entry, null, token, self.activate_after_sign_in, .automatic) catch |err| {
            return self.notice(.warning, "Could not reach {s}: {s}", .{ entry.label, @errorName(err) });
        };
        self.stack.loop.notifyHook(.auth_success, entry.label);
        if (std.mem.eql(u8, entry.id, catalog.chatgpt_id)) self.welcomeToPlanUsage();
    }

    /// Said once, the first time this installation signs in.
    fn welcomeToPlanUsage(self: *Session) void {
        const db = self.agent.options.db;
        const welcomed_key = "chatgpt:welcomed";
        var buffer: [16]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        const welcomed = db.setting(fixed.allocator(), welcomed_key) catch "";
        if (welcomed.len > 0) return;
        self.notice(.info, "You're using your ChatGPT plan. Requests in synth count toward its usage. Manage usage with /usage or at {s}", .{chatgpt_auth.usage_url});
        db.setSetting(welcomed_key, "1") catch {};
    }

    fn signOut(self: *Session, id: ?[]const u8) !void {
        const providers = try self.providerSource();
        const target = id orelse if (std.mem.eql(u8, providers.active_id, catalog.copilot_id)) catalog.copilot_id else catalog.chatgpt_id;
        if (std.mem.eql(u8, target, catalog.copilot_id)) {
            if (self.busy()) return error.Busy;
            try providers.auth.set(catalog.copilot_id, "");
            try providers.auth.save(self.io, providers.auth.path);
            if (std.mem.eql(u8, providers.active_id, target)) {
                providers.backend.client.copilot.signOut();
                self.stack.loop.provider = providers.backend.provider();
                providers.missing = true;
                try self.agent.options.db.setActiveProvider("");
            }
            self.refreshListings();
            return self.notice(.info, "Signed out of GitHub Copilot here. Revoke the OAuth application's access in GitHub settings if needed.", .{});
        }
        if (!std.mem.eql(u8, target, catalog.chatgpt_id)) return error.UnknownProvider;
        const store = providers.chatgpt orelse return error.NoCredentialStore;
        if (self.sign_out != null) return;
        if (!store.isSignedIn()) return self.notice(.info, "Not signed in to ChatGPT.", .{});
        self.sign_out = try SignOutTask.start(self.allocator, self.io, store);
    }

    fn settleSignOut(self: *Session) void {
        const task = self.sign_out orelse return;
        if (!task.isFinished()) return;
        self.sign_out = null;
        const confirmed = task.finish() catch |err| return self.notice(.warning, "Could not sign out of ChatGPT: {s}", .{@errorName(err)});
        self.notice(if (confirmed) .info else .warning, "{s}", .{if (confirmed)
            "Signed out of ChatGPT."
        else
            "Signed out of ChatGPT here, but OpenAI did not confirm it. You can disconnect synth in ChatGPT settings."});

        const providers = self.providerSource() catch return;
        providers.signedOut();
        if (std.mem.eql(u8, providers.active_id, catalog.chatgpt_id)) {
            self.agent.options.db.setActiveProvider("") catch |err| self.notice(.warning, "Could not clear the provider: {s}", .{@errorName(err)});
        }
        self.refreshListings();
    }

    fn toggleMcp(self: *Session, name: []const u8) !void {
        if (self.stack.loop.isBusy()) return error.Busy;
        const mcp_host = &self.stack.mcp_host;
        const server = for (mcp_host.servers) |server| {
            if (std.mem.eql(u8, server.name, name)) break server;
        } else return error.UnknownServer;
        if (!server.enabled) return error.McpServerDisabled;
        if (mcp_host.connecting()) return error.StillConnecting;
        const store = mcp_host.auth orelse return error.NoMcpState;

        self.stack.hook_runtime.cancelBackground();
        const wanted = mcp_host.wants(server);
        try store.setEnabled(server.name, !wanted);
        store.save(server.name) catch |err| self.notice(.warning, "Could not remember that: {s}", .{@errorName(err)});
        if (wanted) {
            if (mcp_host.disconnect(&self.stack.registry, server.name)) try self.stack.loop.useAgent(self.stack.loop.agent.id);
        } else {
            try mcp_host.beginConnectAll(mcp_host.servers, mcp_host.client);
        }
    }

    /// Once servers turned on have been reached: offer their tools, and say
    /// which would not come up.
    fn settleMcp(self: *Session) void {
        if (self.stack.loop.tools != null) return;
        const mcp_host = &self.stack.mcp_host;
        if (!mcp_host.settled()) return;
        const added = mcp_host.install(&self.stack.registry) catch 0;
        if (added > 0) self.stack.loop.useAgent(self.stack.loop.agent.id) catch |err| {
            self.notice(.warning, "Could not offer the new tools: {s}", .{@errorName(err)});
        };
        for (mcp_host.failures.items) |failure| self.notice(.warning, "MCP server {s} failed: {s}", .{ failure.server, failure.reason });
    }

    /// Have sessions to come start on the model this one switched to.
    fn rememberModel(self: *Session) void {
        const model = self.stack.loop.provider.model;
        if (model.len == 0) return;
        const key = std.fmt.allocPrint(self.allocator, "model:{s}", .{self.providerId()}) catch return;
        defer self.allocator.free(key);
        self.agent.options.db.setSetting(key, model) catch |err| self.notice(.warning, "Could not remember the model: {s}", .{@errorName(err)});
    }

    /// Put the model back on the effort last chosen for it, or its default.
    fn restoreEffort(self: *Session) void {
        const loop = &self.stack.loop;
        const remembered = self.agent.options.db.rememberedEffort(self.allocator, self.providerId(), loop.provider.model) catch "";
        defer self.allocator.free(remembered);
        loop.setEffort(remembered);
    }

    /// Judge on the model last chosen for this provider, else the configured one.
    fn restoreReviewModel(self: *Session) void {
        const key = std.fmt.allocPrint(self.allocator, "review_model:{s}", .{self.providerId()}) catch return;
        defer self.allocator.free(key);
        const remembered = self.agent.options.db.setting(self.allocator, key) catch return;
        defer self.allocator.free(remembered);
        self.stack.loop.setReviewModel(if (remembered.len > 0) remembered else self.configuredReviewModel()) catch {};
    }

    fn chooseReviewModel(self: *Session, model: []const u8) !void {
        try self.stack.loop.setReviewModel(if (model.len > 0) model else self.configuredReviewModel());
        const key = try std.fmt.allocPrint(self.allocator, "review_model:{s}", .{self.providerId()});
        defer self.allocator.free(key);
        try self.agent.options.db.setSetting(key, model);
    }

    fn configuredReviewModel(self: *Session) ?[]const u8 {
        return self.stack.loop.model_policy.reviewerModel(self.providerId());
    }

    fn chooseEffort(self: *Session, level: []const u8) !void {
        const loop = &self.stack.loop;
        loop.setEffort(level);
        try self.agent.options.db.rememberEffort(self.allocator, self.providerId(), loop.provider.model, level);
    }

    fn models(self: *Session, arena: std.mem.Allocator, recent: u32) !synth.Models {
        if (self.agent.options.source == .providers) {
            self.model_recent = recent;
            try self.startListings(arena);
            return self.cachedModels(arena);
        }
        const offered = try self.offeredModels(arena);
        const project_id = self.stack.loop.project_id orelse return .{ .offered = offered };
        return .{ .offered = offered, .recent = try self.agent.options.db.recentModels(arena, project_id, recent) };
    }

    fn startListings(self: *Session, arena: std.mem.Allocator) !void {
        if (self.stack.loop.model_policy.restrict_routes) return;
        const providers = self.agent.options.source.providers;
        for (catalog.all, 0..) |entry, i| {
            if (self.model_jobs[i] != null) continue;
            const reach = (try self.modelListingReach(arena, providers, entry)) orelse continue;
            self.model_jobs[i] = try ModelListing.start(self.allocator, self.agent.io, entry, reach);
        }
    }

    fn modelListingReach(self: *Session, arena: std.mem.Allocator, providers: *Providers, entry: catalog.Entry) !?ModelListing.Reach {
        const active = std.mem.eql(u8, entry.id, providers.active_id) and !providers.isMissing();
        if (!active and !entry.ready(providers.auth, providers.chatgpt)) return null;
        return .{
            .host = if (active) providers.backend.currentHost() else try Providers.hostOf(arena, self.agent.options.db, entry),
            .api_key = if (active) providers.backend.currentKey() else providers.auth.key(entry.id),
            .chatgpt = providers.chatgpt,
            .copilot_integration_id = providers.backend.options.copilot_integration_id,
        };
    }

    fn cachedModels(self: *Session, arena: std.mem.Allocator) !synth.Models {
        const providers = self.agent.options.source.providers;
        const db = self.agent.options.db;
        var offered: std.ArrayList(synth.Offered) = .empty;
        var pending: usize = 0;
        for (catalog.all, 0..) |entry, i| {
            if (self.model_jobs[i] != null) pending += 1;
            const reach = (try self.modelListingReach(arena, providers, entry)) orelse continue;
            const cached = self.model_cached[i] orelse continue;
            if (!cached.reach.matches(reach)) continue;
            for (cached.models orelse &.{}) |model| {
                const remembered = db.rememberedEffort(arena, entry.id, model.name) catch "";
                try offered.append(arena, .{
                    .name = model.name,
                    .provider = entry.label,
                    .provider_id = entry.id,
                    .efforts = model.efforts.levels,
                    .effort = model.efforts.pick(remembered),
                });
            }
        }
        const project_id = self.stack.loop.project_id orelse return .{ .offered = offered.items, .pending = pending };
        return .{ .offered = offered.items, .recent = try db.recentModels(arena, project_id, self.model_recent), .pending = pending };
    }

    fn refreshListings(self: *Session) void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        self.startListings(arena) catch |err| self.notice(.warning, "Could not refresh the model list: {s}", .{@errorName(err)});
        self.publishModels(arena);
    }

    fn publishModels(self: *Session, arena: std.mem.Allocator) void {
        const listed = self.cachedModels(arena) catch return;
        self.agent.notifyAll(.synth, synth.method.models_updated, synth.ModelsUpdate{ .sessionId = self.handle, .models = listed });
    }

    fn finishListings(self: *Session) void {
        if (self.agent.options.source != .providers) return;
        const providers = self.agent.options.source.providers;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var changed = false;
        for (&self.model_jobs, 0..) |*slot, i| {
            const job = slot.* orelse continue;
            if (!job.isFinished()) continue;
            job.join();
            slot.* = null;
            changed = true;
            self.finishListing(arena, providers, i, job) catch |err| {
                self.notice(.warning, "Could not refresh the model list: {s}", .{@errorName(err)});
            };
        }
        if (changed) self.publishModels(arena);
    }

    fn finishListing(self: *Session, arena: std.mem.Allocator, providers: *Providers, index: usize, job: *ModelListing) !void {
        errdefer job.destroy();
        if (try self.modelListingReach(arena, providers, job.entry)) |reach| {
            if (!job.reach.matches(reach)) {
                self.model_jobs[index] = try ModelListing.start(self.allocator, self.agent.io, job.entry, reach);
            } else if (job.models != null) {
                if (self.model_cached[index]) |old| old.destroy();
                self.model_cached[index] = job;
                return;
            }
        }
        job.destroy();
    }

    /// Every connected provider's models, each provider asked in turn.
    fn offeredModels(self: *Session, arena: std.mem.Allocator) ![]const synth.Offered {
        const provider = self.stack.loop.provider;
        const db = self.agent.options.db;
        return switch (self.agent.options.source) {
            .providers => |providers| providers.offered(arena, db, provider),
            .provider => Providers.offeredBy(arena, db, "", provider.name, provider),
        };
    }

    fn checkpoints(self: *Session, arena: std.mem.Allocator) ![]const synth.Checkpoint {
        const turns = try self.stack.loop.rewindTurns(arena);
        const out = try arena.alloc(synth.Checkpoint, turns.len);
        for (turns, 0..) |turn, i| out[turns.len - 1 - i] = .{
            .seq = turn.seq,
            .prompt = firstLine(turn.prompt),
            .files = turn.files,
        };
        return out;
    }

    fn allowances(self: *Session, arena: std.mem.Allocator) ![]const synth.Allowance {
        const project_id = self.stack.loop.project_id orelse return &.{};
        const stored = try self.agent.options.db.approvals(project_id, arena);
        const out = try arena.alloc(synth.Allowance, stored.len);
        for (stored, out) |approval, *allowance| allowance.* = .{ .tool = approval.tool, .pattern = approval.pattern };
        return out;
    }

    fn changeAllowances(self: *Session, dropped: []const synth.Allowance, added: []const synth.Allowance) !void {
        const project_id = self.stack.loop.project_id orelse return error.NoProject;
        const db = self.agent.options.db;
        for (added) |allowance| {
            if (self.stack.registry.get(allowance.tool) == null) return error.UnknownTool;
            if (std.mem.trim(u8, allowance.pattern, " \t").len == 0) return error.EmptyAllowance;
        }
        for (dropped) |allowance| try db.removeApproval(project_id, allowance.tool, allowance.pattern);
        for (added) |allowance| try db.addApproval(project_id, allowance.tool, std.mem.trim(u8, allowance.pattern, " \t"));
        try self.stack.loop.reloadAllowances();
    }

    fn search(self: *Session, arena: std.mem.Allocator, query: []const u8, limit: u32) ![]const synth.Hit {
        const project_id = self.stack.loop.project_id orelse return &.{};
        const hits = try self.agent.options.db.search(arena, project_id, query, limit);
        const out = try arena.alloc(synth.Hit, hits.len);
        for (hits, out) |hit, *wired| wired.* = .{
            .handle = hit.public_id,
            .title = hit.title,
            .role = hit.role,
            .excerpt = hit.excerpt,
        };
        return out;
    }

    /// The transcript of the subagent call `index` of message `seq` ran: in
    /// memory while it runs, from the database once it has answered.
    fn subagentTranscript(self: *Session, arena: std.mem.Allocator, seq: u64, index: u32) !synth.Transcript {
        const loop = &self.stack.loop;
        if (loop.pending_seq == seq) {
            if (self.stack.runner.viewable(index)) |child| {
                const messages = child.convo.messages.items;
                const out = try arena.alloc(synth.Message, messages.len);
                for (messages, out) |*msg, *wired| wired.* = try synth.Message.from(arena, msg);
                return .{ .live = true, .messages = out };
            }
        }

        const db = self.agent.options.db;
        const session_id = loop.session_id orelse return error.NoTranscript;
        const message = try db.messageId(session_id, @intCast(seq)) orelse return error.NoTranscript;
        const call = try db.toolCallId(message, index) orelse return error.NoTranscript;
        const child = try db.subagentSession(call) orelse return error.NoTranscript;
        const loaded = try db.loadMessages(arena, child, std.math.maxInt(i64), max_messages);
        std.mem.reverse(Conversation.Message, loaded);
        const out = try arena.alloc(synth.Message, loaded.len);
        for (loaded, out) |*msg, *wired| wired.* = try synth.Message.from(arena, msg);
        return .{ .messages = out };
    }

    fn held(self: *Session, seq: u64) ?*const Conversation.Message {
        for (self.stack.convo.messages.items) |*msg| {
            if (msg.seq == seq) return msg;
        }
        return null;
    }
};

fn callSignature(call: *const Conversation.ToolCall) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, call.status);
    std.hash.autoHash(&hasher, if (call.result) |result| result.len else 0);
    return hasher.final();
}

/// What can change about a message once it is in the transcript: calls
/// settle, and heavy bodies shrink to previews once they are persisted.
fn signature(msg: *const Conversation.Message) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, msg.text.len);
    std.hash.autoHash(&hasher, msg.display_text != null);
    if (msg.display_text) |text| hasher.update(text);
    std.hash.autoHash(&hasher, if (msg.thinking) |text| text.len else 0);
    std.hash.autoHash(&hasher, msg.thinking_ms);
    for (msg.tool_calls) |call| {
        std.hash.autoHash(&hasher, call.status);
        hasher.update(call.arguments);
        std.hash.autoHash(&hasher, if (call.result) |result| result.len else 0);
        std.hash.autoHash(&hasher, call.result_bytes);
        std.hash.autoHash(&hasher, call.elapsed_ms);
    }
    for (msg.attachments) |attachment| std.hash.autoHash(&hasher, attachment.content.len);
    return hasher.final();
}

const testing = std.testing;

/// Answers the first turn by thinking aloud and asking to write a note, or,
/// for a prompt of "ask me", asking which colour; and the second, once the
/// call is settled, with "done". Each answer waits on
/// `gate` after the thinking, so a test can catch a request mid-stream. Offers
/// two models, each at two efforts; only the first can be shown images.
pub const Script = struct {
    gate: std.Io.Event = .is_set,
    model: []const u8 = offered[0],
    effort: []const u8 = "",

    const offered = [_][]const u8{ "scripted", "bigger" };
    const levels = [_][]const u8{ "low", "high" };

    pub fn provider(self: *Script) Provider {
        return .{
            .name = "script",
            .model = self.model,
            .userdata = self,
            .respond = respond,
            .list_models = listModels,
            .set_model = setModel,
            .refresh = refresh,
            .efforts = efforts,
            .set_effort = setEffort,
        };
    }

    fn listModels(_: *anyopaque, allocator: std.mem.Allocator) ![][]const u8 {
        const names = try allocator.alloc([]const u8, offered.len);
        for (offered, names) |name, *copy| copy.* = try allocator.dupe(u8, name);
        return names;
    }

    fn setModel(ptr: *anyopaque, name: []const u8) !Provider.Current {
        const self: *Script = @ptrCast(@alignCast(ptr));
        self.model = for (offered) |known| {
            if (std.mem.eql(u8, known, name)) break known;
        } else return error.UnknownModel;
        return refresh(ptr);
    }

    fn refresh(ptr: *anyopaque) Provider.Current {
        const self: *Script = @ptrCast(@alignCast(ptr));
        return .{
            .model = self.model,
            .name = "script",
            .vision = std.mem.eql(u8, self.model, offered[0]),
            .effort = efforts(ptr, self.model).pick(self.effort),
        };
    }

    fn efforts(_: *anyopaque, _: []const u8) Provider.Efforts {
        return .{ .levels = &levels, .default = levels[0] };
    }

    fn setEffort(ptr: *anyopaque, level: []const u8) void {
        const self: *Script = @ptrCast(@alignCast(ptr));
        self.effort = efforts(ptr, self.model).pick(level);
    }

    fn respond(ptr: *anyopaque, convo: *Conversation, turn: Provider.Turn, allocator: std.mem.Allocator, sink: ?Provider.Sink) !Provider.Reply {
        const self: *Script = @ptrCast(@alignCast(ptr));
        if (sink) |s| {
            s.onThinking(s.userdata, "weighing it up");
            s.onThinkingDone(s.userdata);
        }
        self.gate.waitUncancelable(testing.io);
        if (turn.compacting) return .{ .text = try allocator.dupe(u8, "The story so far.") };
        const last = convo.last();
        if (last != null and last.?.role == .tool) return .{ .text = try allocator.dupe(u8, "done") };

        const calls = try allocator.alloc(Conversation.ToolCall, 1);
        if (last != null and std.mem.eql(u8, last.?.text, "inspect network")) {
            calls[0] = .{
                .id = try allocator.dupe(u8, "network-1"),
                .name = try allocator.dupe(u8, "browser_network"),
                .arguments = try allocator.dupe(u8, "{}"),
            };
            return .{ .text = try allocator.dupe(u8, ""), .tool_calls = calls };
        }
        if (last != null and std.mem.eql(u8, last.?.text, "ask me")) {
            calls[0] = .{
                .id = try allocator.dupe(u8, "call-1"),
                .name = try allocator.dupe(u8, "ask_user"),
                .arguments = try allocator.dupe(u8, "{\"question\":\"Which colour?\",\"options\":[\"red\",\"blue\"]}"),
            };
            return .{ .text = try allocator.dupe(u8, ""), .tool_calls = calls };
        }
        if (last != null and std.mem.eql(u8, last.?.text, "run it")) {
            calls[0] = .{
                .id = try allocator.dupe(u8, "call-1"),
                .name = try allocator.dupe(u8, "bash"),
                .arguments = try allocator.dupe(u8, "{\"command\":\"touch made\"}"),
            };
            return .{ .text = try allocator.dupe(u8, ""), .tool_calls = calls };
        }
        if (last != null and std.mem.startsWith(u8, last.?.text, "run: ")) {
            calls[0] = .{
                .id = try allocator.dupe(u8, "call-1"),
                .name = try allocator.dupe(u8, "bash"),
                .arguments = try std.fmt.allocPrint(allocator, "{{\"command\":{f}}}", .{std.json.fmt(last.?.text["run: ".len..], .{})}),
            };
            return .{ .text = try allocator.dupe(u8, ""), .tool_calls = calls };
        }
        if (last != null and std.mem.eql(u8, last.?.text, "read the note")) {
            calls[0] = .{
                .id = try allocator.dupe(u8, "call-1"),
                .name = try allocator.dupe(u8, "read"),
                .arguments = try allocator.dupe(u8, "{\"path\":\"note.txt\"}"),
            };
            return .{ .text = try allocator.dupe(u8, ""), .tool_calls = calls };
        }
        calls[0] = .{
            .id = try allocator.dupe(u8, "call-1"),
            .name = try allocator.dupe(u8, "write"),
            .arguments = try allocator.dupe(u8, "{\"path\":\"note.txt\",\"content\":\"acp\"}"),
        };
        return .{ .text = try allocator.dupe(u8, "Let me write that down."), .tool_calls = calls };
    }
};

/// An agent in a scratch directory, with sessions in `project/` answered
/// through `Script`, serving on its own thread. For tests, here and of the
/// clients.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    config: Config,
    script: Script,
    db: Database,
    project: []const u8,
    agent: Agent,
    thread: std.Thread,
    /// The agent has stopped serving.
    served: std.atomic.Value(bool),

    pub fn create() !*Fixture {
        const allocator = testing.allocator;
        const io = testing.io;
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.script = .{};
        self.served = .init(false);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.config = .{ .arena = .init(allocator) };
        errdefer self.config.arena.deinit();

        // Its own repository, or the project would be the one these tests live in.
        try self.tmp.dir.createDirPath(io, "project/.git");
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const dir = try arena.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        self.project = try std.fs.path.join(arena, &.{ dir, "project" });

        self.db = try Database.init(allocator, io, try std.fs.path.join(arena, &.{ dir, "synth.db" }));
        errdefer self.db.deinit();
        self.agent = .init(allocator, io, .{
            .config = &self.config,
            .db = &self.db,
            .source = .{ .provider = self.script.provider() },
        });
        return self;
    }

    /// A new client, connected over a socket pair.
    pub fn connect(self: *Fixture) !*Client {
        const far = try self.socket();
        errdefer far.close(testing.io);
        return Client.create(far);
    }

    /// The far end of a new connection to the agent, which the caller owns.
    /// The first starts the agent.
    pub fn socket(self: *Fixture) !std.Io.File {
        const theirs, const ours = try sockets.pair();
        errdefer theirs.close(testing.io);
        const first = self.agent.connectionCount() == 0;
        self.agent.connect(ours, ours) catch |err| {
            ours.close(testing.io);
            return err;
        };
        if (first) self.thread = try std.Thread.spawn(.{}, runAgent, .{self});

        // A missing message fails the test rather than hanging it.
        sockets.timeOutReads(theirs, 10);
        return theirs;
    }

    fn runAgent(self: *Fixture) void {
        self.agent.serve();
        self.served.store(true, .release);
    }

    /// Every client must have closed: the agent serves until the last one has.
    pub fn destroy(self: *Fixture) void {
        self.thread.join();
        self.agent.deinit();
        self.db.deinit();
        self.config.arena.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }
};

/// The far end of a connection, reading messages as they come.
pub const Client = struct {
    file: std.Io.File,
    reader: std.Io.File.Reader,
    writer: std.Io.File.Writer,
    read_buffer: [64 * 1024]u8 = undefined,
    write_buffer: [4096]u8 = undefined,
    lines: rpc.LineReader,
    arena: std.heap.ArenaAllocator,
    next_id: i64 = 1,

    pub fn create(file: std.Io.File) !*Client {
        const self = try testing.allocator.create(Client);
        self.* = .{ .file = file, .reader = undefined, .writer = undefined, .lines = .init(testing.allocator), .arena = .init(testing.allocator) };
        self.reader = file.readerStreaming(testing.io, &self.read_buffer);
        self.writer = file.writerStreaming(testing.io, &self.write_buffer);
        return self;
    }

    /// Hang up, which the agent sees as the end of its input.
    /// Leave `session` on purpose, then hang up.
    pub fn leave(self: *Client, session: []const u8) void {
        self.notify(synth.method.leave, protocol.SessionId{ .sessionId = session }) catch {};
        self.close();
    }

    pub fn close(self: *Client) void {
        _ = std.posix.system.shutdown(self.file.handle, std.posix.SHUT.RDWR);
        self.file.close(testing.io);
        self.lines.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    pub fn request(self: *Client, method: []const u8, params: anytype) !rpc.Id {
        const id: rpc.Id = .{ .number = self.next_id };
        self.next_id += 1;
        try rpc.request(&self.writer.interface, id, method, params);
        try self.writer.interface.flush();
        return id;
    }

    pub fn notify(self: *Client, method: []const u8, params: anytype) !void {
        try rpc.notify(&self.writer.interface, method, params);
        try self.writer.interface.flush();
    }

    pub fn answer(self: *Client, id: rpc.Id, value: anytype) !void {
        try rpc.result(&self.writer.interface, id, value);
        try self.writer.interface.flush();
    }

    /// The next message, or `error.Closed` once the agent hangs up.
    pub fn next(self: *Client) !rpc.Message {
        const arena = self.arena.allocator();
        const line = try self.lines.next(&self.reader.interface) orelse return error.Closed;
        return rpc.Message.parse(arena, try arena.dupe(u8, line));
    }

    /// Read until the reply to `id`, which must be a success.
    pub fn expectResult(self: *Client, id: rpc.Id) !std.json.Value {
        while (true) {
            const message = try self.next();
            if (message.method != null or message.id == null or !message.id.?.eql(id)) continue;
            if (message.err) |err| {
                std.debug.print("request failed: {s}\n", .{err.message});
                return error.RequestFailed;
            }
            return message.result orelse .null;
        }
    }

    pub fn expectError(self: *Client, id: rpc.Id) !rpc.ErrorObject {
        while (true) {
            const message = try self.next();
            if (message.method != null or message.id == null or !message.id.?.eql(id)) continue;
            return message.err orelse error.ExpectedError;
        }
    }

    /// Read until a notification or request for `method`.
    pub fn awaitMethod(self: *Client, method: []const u8) !rpc.Message {
        while (true) {
            const message = try self.next();
            if (std.mem.eql(u8, message.method orelse "", method)) return message;
        }
    }

    /// Read until a `session/update` of `kind`, returning the update.
    pub fn awaitUpdate(self: *Client, kind: []const u8) !std.json.ObjectMap {
        while (true) {
            const message = try self.awaitMethod(protocol.method.session_update);
            const update = message.params.?.object.get("update").?.object;
            if (std.mem.eql(u8, update.get("sessionUpdate").?.string, kind)) return update;
        }
    }

    /// Read until a status matching `wanted`, returning it.
    pub fn awaitStatus(self: *Client, wanted: anytype) !synth.Status {
        while (true) {
            const message = try self.awaitMethod(synth.method.status);
            const status = (try rpc.parse(synth.StatusUpdate, self.arena.allocator(), message.params)).status;
            if (wanted.matches(status)) return status;
        }
    }

    /// Say hello as the TUI does when `speaks_synth`, drawing forms; and
    /// otherwise as an editor that does not.
    pub fn initialize(self: *Client, speaks_synth: bool) !void {
        return self.hello(speaks_synth, speaks_synth);
    }

    pub fn hello(self: *Client, speaks_synth: bool, draws_forms: bool) !void {
        const id = try self.request(protocol.method.initialize, protocol.Initialize{
            .protocolVersion = protocol.version,
            .clientCapabilities = if (draws_forms) .{ .elicitation = .{ .form = .{} } } else .{},
            .clientInfo = .{ .name = "test" },
            ._meta = if (speaks_synth) .{ .synth = .{ .protocol = synth.version } } else null,
        });
        const result = try rpc.parse(protocol.Initialized, self.arena.allocator(), try self.expectResult(id));
        try testing.expectEqual(protocol.version, result.protocolVersion);
    }

    /// Open a session in `cwd`, returning the snapshot that comes before the
    /// reply.
    pub fn open(self: *Client, cwd: []const u8) !synth.Snapshot {
        const id = try self.request(protocol.method.session_new, protocol.NewSession{ .cwd = cwd });
        const message = try self.next();
        try testing.expectEqualStrings(synth.method.snapshot, message.method.?);
        const snapshot = try rpc.parse(synth.Snapshot, self.arena.allocator(), message.params);
        const setup = try rpc.parse(protocol.SessionSetup, self.arena.allocator(), try self.expectResult(id));
        try testing.expectEqualStrings(snapshot.sessionId, setup.sessionId);
        return snapshot;
    }

    pub fn prompt(self: *Client, session: []const u8, text: []const u8) !rpc.Id {
        return self.request(protocol.method.session_prompt, .{
            .sessionId = session,
            .prompt = .{.{ .type = "text", .text = text }},
        });
    }

    /// Read until a permission request, returning its id and the call it
    /// asks about.
    pub fn awaitPermission(self: *Client) !struct { id: rpc.Id, call: []const u8 } {
        const message = try self.awaitMethod(protocol.method.session_request_permission);
        const asked = try rpc.parse(protocol.RequestPermission, self.arena.allocator(), message.params);
        return .{ .id = message.id.?, .call = asked.toolCall.toolCallId };
    }

    pub fn choose(self: *Client, id: rpc.Id, option: []const u8) !void {
        try self.answer(id, .{ .outcome = .{ .outcome = "selected", .optionId = option } });
    }

    pub fn stopReason(self: *Client, id: rpc.Id) !protocol.StopReason {
        return (try rpc.parse(protocol.Prompted, self.arena.allocator(), try self.expectResult(id))).stopReason;
    }
};

test "a synth client opens a session and has its snapshot before the reply" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();

    const early = try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    try testing.expectEqual(rpc.code.invalid_request, (try client.expectError(early)).code);
    try client.initialize(true);

    const snapshot = try client.open(fixture.project);
    try testing.expect(std.mem.startsWith(u8, snapshot.sessionId, "ses_"));
    try testing.expectEqualStrings(fixture.project, snapshot.status.root);
    try testing.expectEqual(Loop.State.idle, snapshot.status.state);
    try testing.expectEqual(@as(usize, 0), snapshot.messages.len);

    const unknown = try client.request("session/fly", .{});
    try testing.expectEqual(rpc.code.method_not_found, (try client.expectError(unknown)).code);
    const relative = try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = "project" });
    try testing.expectEqualStrings("cwd must be an absolute path", (try client.expectError(relative)).message);
}

test "an idle ACP session delivers file hooks without a client request" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const io = testing.io;
    const a = fixture.arena.allocator();
    fixture.config.hooks.file_changed = &.{.{
        .matcher = "watched.txt",
        .command = "printf '%s' '{\"systemMessage\":\"idle file hook ran\"}'",
    }};
    const state_path = try std.fs.path.join(a, &.{ fixture.project, "hook-trust.json" });
    fixture.config.hook_state_path = state_path;
    var store = try HookStore.Store.init(testing.allocator, io, null);
    defer store.deinit();
    const discovered = try HookStore.discover(a, io, fixture.config.hooks, fixture.project, null, store);
    try store.put(discovered.file_changed[0].id, .{ .trusted = true });
    try store.save(io, state_path);

    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(try client.prompt(session, "read the note")));
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "project/watched.txt", .data = "changed while idle" });

    const message = try client.awaitMethod(synth.method.notice);
    const reported = try rpc.parse(synth.Notice, a, message.params);
    try testing.expectEqualStrings(session, reported.sessionId);
    try testing.expect(std.mem.indexOf(u8, reported.text, "idle file hook ran") != null);
}

test "a turn runs, its approval asked as a permission request and its prompt answered at the end" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    const arena = client.arena.allocator();

    fixture.script.gate.reset();
    const prompted = try client.prompt(session, "make a note");
    var thinking: std.ArrayList(u8) = .empty;
    while (!std.mem.eql(u8, thinking.items, "weighing it up")) {
        const message = try client.awaitMethod(synth.method.stream);
        const update = try rpc.parse(synth.StreamUpdate, arena, message.params);
        try thinking.appendSlice(arena, update.stream.thinking);
    }
    fixture.script.gate.set(testing.io);

    const status = try client.awaitStatus(struct {
        fn matches(_: @This(), got: synth.Status) bool {
            return got.state == .awaiting_approval;
        }
    }{});
    const asked = try client.awaitPermission();
    try testing.expectEqualStrings(try updates.toolCallId(arena, status.pending_seq.?, 0), asked.call);

    try client.choose(asked.id, "once");
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(prompted));

    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(arena, &.{ fixture.project, "note.txt" }), arena, .limited(64));
    try testing.expectEqualStrings("acp", written);

    const loaded = try client.request(synth.method.load_tool_result, synth.LoadToolResult{ .sessionId = session, .seq = status.pending_seq.?, .call = 0 });
    try testing.expect((try client.expectResult(loaded)).string.len > 0);
}

test "a prompt sent while busy steers the turn, and both are answered when it ends" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;

    const arena = client.arena.allocator();
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(arena, &.{ fixture.project, "steered file.txt" }),
        .data = "a steered file",
    });

    fixture.script.gate.reset();
    const first = try client.prompt(session, "make a note");
    const second = try client.request(protocol.method.session_prompt, .{
        .sessionId = session,
        .prompt = .{
            .{ .type = "text", .text = "and this @\"steered file.txt\"" },
            .{ .type = "resource", .resource = .{ .uri = "pasted", .text = "a long paste" } },
        },
    });
    _ = try client.awaitStatus(struct {
        fn matches(_: @This(), got: synth.Status) bool {
            return got.steering.len == 1;
        }
    }{});
    fixture.script.gate.set(testing.io);
    try client.choose((try client.awaitPermission()).id, "once");

    const steered = while (true) {
        const message = try client.awaitMethod(synth.method.appended);
        const appended = try rpc.parse(synth.Appended, client.arena.allocator(), message.params);
        if (std.mem.eql(u8, appended.message.text, "and this @\"steered file.txt\"")) break appended.message;
    };
    try testing.expectEqual(2, steered.attachments.len);
    try testing.expectEqualStrings("a steered file", steered.attachments[0].content);
    try testing.expectEqualStrings("a long paste", steered.attachments[1].content);
    try client.choose((try client.awaitPermission()).id, "deny");
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(first));
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(second));
}

test "a linked file in the project is attached, and any other link named in the text" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    const arena = client.arena.allocator();
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fs.path.join(arena, &.{ fixture.project, "linked file.txt" }), .data = "linked text" });

    const prompted = try client.request(protocol.method.session_prompt, .{
        .sessionId = session,
        .prompt = .{
            .{ .type = "text", .text = "read these" },
            .{ .type = "resource_link", .name = "linked file.txt", .uri = try std.fmt.allocPrint(arena, "file://{s}/linked%20file.txt", .{fixture.project}) },
            .{ .type = "resource_link", .name = "passwd", .uri = "file:///etc/passwd" },
            .{ .type = "resource_link", .name = "docs", .uri = "https://example.com/docs" },
        },
    });
    const sent = while (true) {
        const message = try client.awaitMethod(synth.method.appended);
        const appended = try rpc.parse(synth.Appended, arena, message.params);
        if (appended.message.role == .user) break appended.message;
    };
    try testing.expectEqualStrings("read these\nfile:///etc/passwd\nhttps://example.com/docs", sent.text);
    try testing.expectEqual(1, sent.attachments.len);
    try testing.expectEqualStrings("linked file.txt", sent.attachments[0].path);
    try testing.expectEqualStrings("linked text", sent.attachments[0].content);

    try client.choose((try client.awaitPermission()).id, "deny");
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(prompted));
}

test "a client that offers its view of files is where file tools read and write" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    _ = try client.expectResult(try client.request(protocol.method.initialize, protocol.Initialize{
        .protocolVersion = protocol.version,
        .clientCapabilities = .{ .fs = .{ .readTextFile = true, .writeTextFile = true } },
        ._meta = .{ .synth = .{ .protocol = synth.version } },
    }));
    const session = (try client.open(fixture.project)).sessionId;
    const note = try std.fs.path.join(arena, &.{ fixture.project, "note.txt" });

    const writing = try client.prompt(session, "make a note");
    try client.choose((try client.awaitPermission()).id, "once");
    const write = try client.awaitMethod(protocol.method.fs_write_text_file);
    const written = try rpc.parse(protocol.WriteTextFile, arena, write.params);
    try testing.expectEqualStrings(note, written.path);
    try testing.expectEqualStrings("acp", written.content);
    try client.answer(write.id.?, protocol.Empty{});
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(writing));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, note, .{}));

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = note, .data = "saved" });
    const reading = try client.prompt(session, "read the note");
    const read = try client.awaitMethod(protocol.method.fs_read_text_file);
    try testing.expectEqualStrings(note, (try rpc.parse(protocol.ReadTextFile, arena, read.params)).path);
    try client.answer(read.id.?, protocol.TextFile{ .content = "unsaved" });
    const result = while (true) {
        const message = try client.awaitMethod(synth.method.appended);
        const appended = try rpc.parse(synth.Appended, arena, message.params);
        if (appended.message.role == .tool) break appended.message.text;
    };
    try testing.expect(std.mem.indexOf(u8, result, "unsaved") != null);
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(reading));

    const abandoned = try client.prompt(session, "read the note");
    const unanswered = try client.awaitMethod(protocol.method.fs_read_text_file);
    try client.notify(protocol.method.session_cancel, protocol.SessionId{ .sessionId = session });
    const withdrawn = try client.awaitMethod(protocol.method.cancel_request);
    const cancel = try rpc.parse(protocol.CancelRequest, arena, withdrawn.params);
    try testing.expect(unanswered.id.?.eql(rpc.Id.from(cancel.requestId).?));
    try testing.expectEqual(protocol.StopReason.cancelled, try client.stopReason(abandoned));
}

test "a resumed session is not replayed, and a deleted one is gone" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    try client.initialize(false);

    const opened = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project }));
    const session = (try rpc.parse(protocol.SessionSetup, arena, opened)).sessionId;
    const prompted = try client.prompt(session, "make a note");
    try client.choose((try client.awaitPermission()).id, "deny");
    _ = try client.stopReason(prompted);
    _ = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project }));

    const resumed = try client.request(protocol.method.session_resume, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    while (true) {
        const message = try client.next();
        if (message.method == null and message.id != null and message.id.?.eql(resumed)) {
            try testing.expect(message.err == null);
            break;
        }
        if (message.method) |method| if (std.mem.eql(u8, method, protocol.method.session_update)) {
            const update = message.params.?.object.get("update").?.object.get("sessionUpdate").?.string;
            try testing.expect(!std.mem.eql(u8, update, "user_message_chunk"));
        };
    }

    _ = try client.expectResult(try client.request(protocol.method.session_delete, protocol.SessionId{ .sessionId = session }));
    const listed = try rpc.parse(protocol.SessionList, arena, try client.expectResult(try client.request(protocol.method.session_list, protocol.ListSessions{ .cwd = fixture.project })));
    for (listed.sessions) |info| try testing.expect(!std.mem.eql(u8, info.sessionId, session));
    const again = try client.request(protocol.method.session_delete, protocol.SessionId{ .sessionId = session });
    try testing.expectEqualStrings("no such session", (try client.expectError(again)).message);
}

test "the MCP servers a client brings join the session's, but for those synth cannot reach" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    const initialized = try rpc.parse(protocol.Initialized, arena, try client.expectResult(try client.request(protocol.method.initialize, protocol.Initialize{
        .protocolVersion = protocol.version,
    })));
    try testing.expect(initialized.agentCapabilities.mcpCapabilities.http);

    _ = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project, .mcpServers = &.{
        .{ .name = "editor", .command = "definitely-not-a-real-program-xyz", .env = &.{.{ .name = "TOKEN", .value = "t" }} },
        .{ .type = "http", .name = "docs", .url = "http://127.0.0.1:9/mcp", .headers = &.{.{ .name = "Authorization", .value = "Bearer k" }} },
        .{ .type = "sse", .name = "old", .url = "http://127.0.0.1:9/sse" },
    } }));

    const servers = fixture.agent.session.?.stack.mcp_host.servers;
    try testing.expectEqual(@as(usize, 2), servers.len);
    try testing.expectEqualStrings("editor", servers[0].name);
    try testing.expectEqualStrings("TOKEN", servers[0].transport.stdio.env[0].name);
    try testing.expectEqualStrings("docs", servers[1].name);
    try testing.expectEqualStrings("Bearer k", servers[1].transport.http.headers[0].value);
}

test "a client without synth's extension is offered commands, and told notices and compactions when it asks" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    _ = try client.expectResult(try client.request(protocol.method.initialize, protocol.Initialize{
        .protocolVersion = protocol.version,
        .clientCapabilities = .{ .session = .{ .notices = .{}, .compaction = .{} } },
    }));

    const opened = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project, .mcpServers = &.{
        .{ .name = "editor", .command = "definitely-not-a-real-program-xyz" },
    } }));
    const session = (try rpc.parse(protocol.SessionSetup, arena, opened)).sessionId;
    const commands = (try client.awaitUpdate("available_commands_update")).get("availableCommands").?.array.items;
    try testing.expectEqualStrings("compact", commands[0].object.get("name").?.string);

    const told = try client.awaitUpdate("notice");
    try testing.expectEqualStrings("warning", told.get("severity").?.string);
    try testing.expect(std.mem.startsWith(u8, told.get("title").?.string, "MCP server editor failed"));

    const prompted = try client.prompt(session, "make a note");
    try client.choose((try client.awaitPermission()).id, "deny");
    _ = try client.stopReason(prompted);

    const compacting = try client.prompt(session, "/compact");
    while (true) {
        const update = try client.awaitUpdate("compaction_update");
        if (!std.mem.eql(u8, update.get("status").?.string, "completed")) continue;
        try testing.expectEqualStrings("The story so far.", update.get("summary").?.array.items[0].object.get("text").?.string);
        break;
    }
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(compacting));
}

test "a client that keeps terminals runs commands in one, shown in the call's card" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    _ = try client.expectResult(try client.request(protocol.method.initialize, protocol.Initialize{
        .protocolVersion = protocol.version,
        .clientCapabilities = .{ .terminal = true },
    }));
    const opened = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project }));
    const session = (try rpc.parse(protocol.SessionSetup, arena, opened)).sessionId;

    const ran = try client.prompt(session, "run it");
    try client.choose((try client.awaitPermission()).id, "once");
    const create = try client.awaitMethod(protocol.method.terminal_create);
    const asked = try rpc.parse(protocol.CreateTerminal, arena, create.params);
    try testing.expectEqualStrings("bash", asked.command);
    try testing.expectEqualStrings("touch made", asked.args[1]);
    try client.answer(create.id.?, protocol.TerminalCreated{ .terminalId = "term-1" });
    const exit = try client.awaitMethod(protocol.method.terminal_wait_for_exit);
    try client.answer(exit.id.?, protocol.ExitStatus{ .exitCode = 0 });
    const output = try client.awaitMethod(protocol.method.terminal_output);
    try client.answer(output.id.?, protocol.TerminalOutput{ .output = "hi\n" });
    const release = try client.awaitMethod(protocol.method.terminal_release);
    try client.answer(release.id.?, protocol.Empty{});

    var shown = false;
    while (true) {
        const message = try client.next();
        if (message.method == null and message.id != null and message.id.?.eql(ran)) break;
        if (!std.mem.eql(u8, message.method orelse "", protocol.method.session_update)) continue;
        const update = message.params.?.object.get("update").?.object;
        if (!std.mem.eql(u8, update.get("sessionUpdate").?.string, "tool_call_update")) continue;
        const status = update.get("status") orelse continue;
        if (!std.mem.eql(u8, status.string, "completed")) continue;
        const content = update.get("content").?.array.items[0].object;
        try testing.expectEqualStrings("terminal", content.get("type").?.string);
        try testing.expectEqualStrings("term-1", content.get("terminalId").?.string);
        shown = true;
    }
    try testing.expect(shown);

    const abandoned = try client.prompt(session, "run it");
    try client.choose((try client.awaitPermission()).id, "once");
    const again = try client.awaitMethod(protocol.method.terminal_create);
    try client.answer(again.id.?, protocol.TerminalCreated{ .terminalId = "term-2" });
    _ = try client.awaitMethod(protocol.method.terminal_wait_for_exit);
    try client.notify(protocol.method.session_cancel, protocol.SessionId{ .sessionId = session });
    const kill = try client.awaitMethod(protocol.method.terminal_kill);
    try testing.expectEqualStrings("term-2", (try rpc.parse(protocol.TerminalRef, arena, kill.params)).terminalId);
    try client.answer(kill.id.?, protocol.Empty{});
    const let_go = try client.awaitMethod(protocol.method.terminal_release);
    try client.answer(let_go.id.?, protocol.Empty{});
    try testing.expectEqual(protocol.StopReason.cancelled, try client.stopReason(abandoned));
}

test "the first answer to a permission request wins, and the rest are taken back" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const first = try fixture.connect();
    defer first.close();
    const second = try fixture.connect();
    defer second.close();
    try first.initialize(true);
    try second.initialize(false);
    const session = (try first.open(fixture.project)).sessionId;
    const join = try second.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    _ = try second.expectResult(join);

    const prompted = try first.prompt(session, "make a note");
    const mine = try first.awaitPermission();
    const theirs = try second.awaitPermission();
    try testing.expectEqualStrings(mine.call, theirs.call);

    try second.choose(theirs.id, "once");
    const withdrawn = try first.awaitMethod(protocol.method.cancel_request);
    const cancel = try rpc.parse(protocol.CancelRequest, first.arena.allocator(), withdrawn.params);
    try testing.expect(mine.id.eql(rpc.Id.from(cancel.requestId).?));

    try first.choose(mine.id, "deny");
    try testing.expectEqual(protocol.StopReason.end_turn, try first.stopReason(prompted));
    const written = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fs.path.join(first.arena.allocator(), &.{ fixture.project, "note.txt" }), first.arena.allocator(), .limited(64));
    try testing.expectEqualStrings("acp", written);
}

test "a cancelled turn takes its permission request back and answers its prompt cancelled" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;

    const prompted = try client.prompt(session, "make a note");
    const asked = try client.awaitPermission();
    try client.notify(protocol.method.session_cancel, protocol.SessionId{ .sessionId = session });
    _ = try client.awaitMethod(protocol.method.cancel_request);
    try client.choose(asked.id, "once");
    try testing.expectEqual(protocol.StopReason.cancelled, try client.stopReason(prompted));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(testing.io, try std.fs.path.join(client.arena.allocator(), &.{ fixture.project, "note.txt" }), .{}));
}

test "a client that did not ask for synth's extension is sent none of it" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(false);

    const id = try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    const message = try client.next();
    try testing.expect(message.method == null);
    try testing.expect(message.id.?.eql(id));
    const setup = try rpc.parse(protocol.SessionSetup, client.arena.allocator(), message.result);
    try testing.expectEqualStrings(agents.default_id, setup.modes.?.currentModeId);
    try testing.expectEqualStrings("scripted", setup.configOptions[0].currentValue);
}

test "a client without synth's extension is told the turn as session updates, and replayed it on load" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(false);
    const arena = client.arena.allocator();

    const opened = try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    const session = (try rpc.parse(protocol.SessionSetup, arena, try client.expectResult(opened))).sessionId;

    const Told = struct {
        thinking: std.ArrayList(u8) = .empty,
        text: std.ArrayList(u8) = .empty,
        user: std.ArrayList(u8) = .empty,
        calls: std.ArrayList(std.json.ObjectMap) = .empty,

        fn take(self: *@This(), a: std.mem.Allocator, message: rpc.Message) !void {
            try testing.expectEqualStrings(protocol.method.session_update, message.method.?);
            const update = message.params.?.object.get("update").?.object;
            const kind = update.get("sessionUpdate").?.string;
            const text = if (update.get("content")) |content| switch (content) {
                .object => |object| object.get("text").?.string,
                else => "",
            } else "";
            if (std.mem.eql(u8, kind, "agent_thought_chunk")) try self.thinking.appendSlice(a, text);
            if (std.mem.eql(u8, kind, "agent_message_chunk")) try self.text.appendSlice(a, text);
            if (std.mem.eql(u8, kind, "user_message_chunk")) try self.user.appendSlice(a, text);
            if (std.mem.startsWith(u8, kind, "tool_call")) try self.calls.append(a, update);
        }
    };

    var live: Told = .{};
    const prompted = try client.prompt(session, "make a note");
    while (true) {
        const message = try client.next();
        if (message.id != null and message.id.?.eql(prompted)) {
            try testing.expectEqualStrings("end_turn", message.result.?.object.get("stopReason").?.string);
            break;
        }
        if (std.mem.eql(u8, message.method orelse "", protocol.method.session_request_permission)) {
            try client.choose(message.id.?, "once");
            continue;
        }
        try live.take(arena, message);
    }
    try testing.expectEqualStrings("weighing it upweighing it up", live.thinking.items);
    try testing.expectEqualStrings("Let me write that down.done", live.text.items);
    try testing.expectEqualStrings("", live.user.items);
    const first = live.calls.items[0];
    const last = live.calls.items[live.calls.items.len - 1];
    try testing.expectEqualStrings("tool_call", first.get("sessionUpdate").?.string);
    try testing.expectEqualStrings("write note.txt", first.get("title").?.string);
    try testing.expectEqualStrings("edit", first.get("kind").?.string);
    try testing.expectEqualStrings("tool_call_update", last.get("sessionUpdate").?.string);
    try testing.expectEqualStrings(first.get("toolCallId").?.string, last.get("toolCallId").?.string);
    try testing.expectEqualStrings("completed", last.get("status").?.string);

    const other = try fixture.connect();
    defer other.close();
    try other.initialize(false);
    const load = try other.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    var replayed: Told = .{};
    while (true) {
        const message = try other.next();
        if (message.id != null and message.id.?.eql(load)) break;
        try replayed.take(other.arena.allocator(), message);
    }
    try testing.expectEqualStrings("make a note", replayed.user.items);
    try testing.expectEqualStrings("Let me write that down.done", replayed.text.items);
    try testing.expectEqual(@as(usize, 1), replayed.calls.items.len);
    try testing.expectEqualStrings("completed", replayed.calls.items[0].get("status").?.string);
}

/// The result a standard client is told the call `id` settled with,
/// checking that it was never put a question on the way.
fn settledWith(client: *Client, id: []const u8) ![]const u8 {
    while (true) {
        const message = try client.next();
        try testing.expect(!std.mem.eql(u8, message.method orelse "", protocol.method.elicitation_create));
        if (!std.mem.eql(u8, message.method orelse "", protocol.method.session_update)) continue;
        const update = message.params.?.object.get("update").?.object;
        if (!std.mem.eql(u8, update.get("sessionUpdate").?.string, "tool_call_update")) continue;
        if (!std.mem.eql(u8, update.get("toolCallId").?.string, id)) continue;
        if (!std.mem.eql(u8, update.get("status").?.string, "completed")) continue;
        return update.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string;
    }
}

test "a question is put as a form to the clients that draw them, and the answer given goes in" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    const editor = try fixture.connect();
    defer editor.close();
    try editor.hello(false, false);

    const prompted = try client.prompt(session, "ask me");
    const message = try client.awaitMethod(protocol.method.elicitation_create);
    const asked = try rpc.parse(protocol.FormElicitation(updates.Question), client.arena.allocator(), message.params);
    try testing.expectEqualStrings("Which colour?", asked.message);
    try testing.expectEqualStrings("blue", asked.requestedSchema.properties.answer.oneOf.?[1].@"const");
    try client.answer(message.id.?, .{ .action = "accept", .content = .{ .other = "green" } });

    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(prompted));
    try testing.expectEqualStrings("green", try settledWith(editor, asked.toolCallId.?));
    const another = try client.prompt(session, "ask me");
    const choice = try client.awaitMethod(protocol.method.elicitation_create);
    try client.answer(choice.id.?, .{ .action = "accept", .content = .{ .answer = "blue" } });
    try testing.expectEqual(protocol.StopReason.end_turn, try client.stopReason(another));
    const stored = (try fixture.db.sessionByHandle(session)).?;
    const evidence = try fixture.db.humanIntent(testing.allocator, stored);
    defer evidence.deinit(testing.allocator);
    var typed = false;
    for (evidence.messages) |word| {
        if (word.origin != .human) continue;
        if (std.mem.eql(u8, word.text, "green")) typed = true;
        try testing.expect(!std.mem.eql(u8, word.text, "blue"));
    }
    try testing.expect(typed);
}

test "a question no one connected can answer is answered so, and the turn goes on" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const editor = try fixture.connect();
    defer editor.close();
    try editor.hello(false, false);
    const opened = try editor.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    const session = (try rpc.parse(protocol.SessionSetup, editor.arena.allocator(), try editor.expectResult(opened))).sessionId;

    _ = try editor.prompt(session, "ask me");
    var seq: ?[]const u8 = null;
    while (seq == null) {
        const message = try editor.next();
        if (!std.mem.eql(u8, message.method orelse "", protocol.method.session_update)) continue;
        const update = message.params.?.object.get("update").?.object;
        if (std.mem.eql(u8, update.get("sessionUpdate").?.string, "tool_call")) seq = update.get("toolCallId").?.string;
    }
    try testing.expectEqualStrings(unanswerable, try settledWith(editor, seq.?));
    const stored = (try fixture.db.sessionByHandle(session)).?;
    const evidence = try fixture.db.humanIntent(testing.allocator, stored);
    defer evidence.deinit(testing.allocator);
    for (evidence.messages) |word| {
        if (word.origin == .human) try testing.expect(!std.mem.eql(u8, word.text, unanswerable));
    }
}

test "a declined question tells the model so" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const editor = try fixture.connect();
    defer editor.close();
    try editor.hello(false, true);
    const opened = try editor.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    const session = (try rpc.parse(protocol.SessionSetup, editor.arena.allocator(), try editor.expectResult(opened))).sessionId;

    _ = try editor.prompt(session, "ask me");
    const message = try editor.awaitMethod(protocol.method.elicitation_create);
    const asked = try rpc.parse(protocol.FormElicitation(updates.Question), editor.arena.allocator(), message.params);
    try editor.answer(message.id.?, .{ .action = "decline" });
    try testing.expectEqualStrings(declined, try settledWith(editor, asked.toolCallId.?));
    const stored = (try fixture.db.sessionByHandle(session)).?;
    const evidence = try fixture.db.humanIntent(testing.allocator, stored);
    defer evidence.deinit(testing.allocator);
    for (evidence.messages) |word| {
        if (word.origin == .human) try testing.expect(!std.mem.eql(u8, word.text, declined));
    }
}

test "a model and its effort are chosen through config options, and remembered" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const snapshot = try client.open(fixture.project);
    const session = snapshot.sessionId;
    try testing.expect(snapshot.status.switchable);
    try testing.expectEqualStrings("low", snapshot.status.effort);
    const arena = client.arena.allocator();

    const set = struct {
        fn run(c: *Client, id: []const u8, config: []const u8, value: []const u8) !protocol.ConfigOptions {
            const asked = try c.request(protocol.method.session_set_config_option, protocol.SetConfigOption{ .sessionId = id, .configId = config, .value = value });
            return rpc.parse(protocol.ConfigOptions, c.arena.allocator(), try c.expectResult(asked));
        }
    }.run;
    try testing.expectEqualStrings("high", (try set(client, session, protocol.config_effort, "high")).configOptions[1].currentValue);
    const bigger = try set(client, session, protocol.config_model, "bigger");
    try testing.expectEqualStrings("bigger", bigger.configOptions[0].currentValue);
    try testing.expectEqualStrings("low", bigger.configOptions[1].currentValue);
    try testing.expectEqualStrings("high", (try set(client, session, protocol.config_model, "scripted")).configOptions[1].currentValue);

    const listed = try client.request(synth.method.models, synth.ListModels{ .sessionId = session });
    const models = try rpc.parse(synth.Models, arena, try client.expectResult(listed));
    try testing.expectEqual(@as(usize, 2), models.offered.len);
    try testing.expectEqualStrings("high", models.offered[0].effort);

    const missing = try client.request(protocol.method.session_set_config_option, protocol.SetConfigOption{ .sessionId = session, .configId = protocol.config_model, .value = "missing" });
    try testing.expectEqualStrings("no such model from this provider", (try client.expectError(missing)).message);
}

test "ACP still answers requests while a hook decides whether to switch models" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const io = testing.io;
    const a = fixture.arena.allocator();
    fixture.config.hooks.pre_model_switch = &.{.{
        .command = "while [ ! -f reject-switch ]; do sleep 0.01; done; exit 2",
    }};
    fixture.config.hook_state_path = try std.fs.path.join(a, &.{ fixture.project, "hook-trust.json" });
    var store = try HookStore.Store.init(testing.allocator, io, null);
    defer store.deinit();
    const discovered = try HookStore.discover(a, io, fixture.config.hooks, fixture.project, null, store);
    try store.put(discovered.pre_model_switch[0].id, .{ .trusted = true });
    try store.save(io, fixture.config.hook_state_path.?);

    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    const request: protocol.SetConfigOption = .{ .sessionId = session, .configId = protocol.config_model, .value = "bigger" };
    const asked = try client.request(protocol.method.session_set_config_option, request);
    const listed = try client.request(synth.method.models, synth.ListModels{ .sessionId = session });
    _ = try client.expectResult(listed);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "project/reject-switch", .data = "" });
    try testing.expectEqualStrings(HooksCopy.blocked, (try client.expectError(asked)).message);

    const effort = try client.request(protocol.method.session_set_config_option, protocol.SetConfigOption{
        .sessionId = session,
        .configId = protocol.config_effort,
        .value = "high",
    });
    const options = try rpc.parse(protocol.ConfigOptions, a, try client.expectResult(effort));
    try testing.expectEqualStrings("scripted", options.configOptions[0].currentValue);
}

test "a client without synth's extension is offered every model once the session opens" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    const arena = client.arena.allocator();
    try client.initialize(false);

    const opened = try client.expectResult(try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project }));
    const session = (try rpc.parse(protocol.SessionSetup, arena, opened)).sessionId;
    const update = try client.awaitUpdate("config_option_update");
    const options = try rpc.parse(protocol.ConfigOptions, arena, .{ .object = update });
    try testing.expectEqual(@as(usize, 2), options.configOptions[0].options.len);
    try testing.expectEqualStrings("bigger", options.configOptions[0].options[1].value.?);

    const chosen = try client.request(protocol.method.session_set_config_option, protocol.SetConfigOption{ .sessionId = session, .configId = protocol.config_model, .value = "bigger" });
    const after = try rpc.parse(protocol.ConfigOptions, arena, try client.expectResult(chosen));
    try testing.expectEqualStrings("bigger", after.configOptions[0].currentValue);
    try testing.expectEqual(@as(usize, 2), after.configOptions[0].options.len);
}

test "a model picked from any provider names its provider, and only a catalog id counts as one" {
    const arena = testing.allocator;
    const value = try modelValue(arena, "ollama-cloud", "gpt-oss:120b");
    defer arena.free(value);
    try testing.expectEqualStrings("ollama-cloud/gpt-oss:120b", value);
    try testing.expectEqualStrings("gpt-oss:120b", try modelValue(arena, "", "gpt-oss:120b"));

    const routed = chosenModel("openai-compat/meta-llama/llama-3-70b");
    try testing.expectEqualStrings("openai-compat", routed.provider.?);
    try testing.expectEqualStrings("meta-llama/llama-3-70b", routed.model);

    const plain = chosenModel("meta-llama/llama-3-70b");
    try testing.expect(plain.provider == null);
    try testing.expectEqualStrings("meta-llama/llama-3-70b", plain.model);
}

test "a session is listed once spoken in, loads back with its transcript, and an empty one is not kept" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const arena = client.arena.allocator();
    const session = (try client.open(fixture.project)).sessionId;

    const prompted = try client.prompt(session, "make a note");
    try client.choose((try client.awaitPermission()).id, "once");
    _ = try client.stopReason(prompted);
    const empty = (try client.open(fixture.project)).sessionId;

    const list = struct {
        fn run(c: *Client, cwd: ?[]const u8) !protocol.SessionList {
            const asked = try c.request(protocol.method.session_list, protocol.ListSessions{ .cwd = cwd });
            return rpc.parse(protocol.SessionList, c.arena.allocator(), try c.expectResult(asked));
        }
    }.run;
    const listed = try list(client, fixture.project);
    try testing.expectEqual(@as(usize, 1), listed.sessions.len);
    try testing.expectEqualStrings(session, listed.sessions[0].sessionId);
    try testing.expect(listed.sessions[0]._meta.?.synth.messages >= 4);
    try testing.expect(std.mem.endsWith(u8, listed.sessions[0].updatedAt.?, "Z"));
    try testing.expect(!listed.sessions[0]._meta.?.synth.live);

    const load = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    const reloaded = try rpc.parse(synth.Snapshot, arena, (try client.awaitMethod(synth.method.snapshot)).params);
    _ = try client.expectResult(load);
    try testing.expectEqualStrings(session, reloaded.sessionId);
    try testing.expect(reloaded.messages.len >= 4);

    const gone = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = empty, .cwd = fixture.project });
    try testing.expectEqualStrings("no such session", (try client.expectError(gone)).message);
    try testing.expectEqual(@as(usize, 1), (try list(client, null)).sessions.len);
}

test "a session listens on its socket, where a client can attach to it and nothing else" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const socket_dir = try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.project).?, "sockets" });
    fixture.agent.options.socket_dir = socket_dir;
    const host = try fixture.connect();
    defer host.close();
    try host.initialize(true);
    const session = (try host.open(fixture.project)).sessionId;

    const path = try sockets.pathFor(fixture.arena.allocator(), socket_dir, session);
    const guest = try Client.create(try sockets.connect(path));
    defer guest.close();
    try guest.initialize(false);

    const new = try guest.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    try testing.expect(std.mem.startsWith(u8, (try guest.expectError(new)).message, "this process hosts one session"));
    const other = try guest.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_elsewhere", .cwd = fixture.project });
    try testing.expectEqualStrings("no such session", (try guest.expectError(other)).message);
    const attach = try guest.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    _ = try guest.expectResult(attach);

    const close = try host.request(protocol.method.session_close, protocol.SessionId{ .sessionId = session });
    try testing.expect(try host.expectResult(close) == .object);
    while (guest.next()) |_| {} else |err| try testing.expectEqual(error.Closed, err);
    try testing.expectError(error.NotListening, sockets.connect(path));
}

test "a client that attaches while a call waits is asked about it too" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const socket_dir = try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.project).?, "sockets" });
    fixture.agent.options.socket_dir = socket_dir;
    const host = try fixture.connect();
    try host.initialize(true);
    const session = try fixture.arena.allocator().dupe(u8, (try host.open(fixture.project)).sessionId);
    defer host.leave(session);
    const prompted = try host.prompt(session, "make a note");
    const mine = try host.awaitPermission();

    const guest = try Client.create((try sockets.reach(fixture.arena.allocator(), socket_dir, session)).?);
    defer guest.leave(session);
    try guest.initialize(true);
    const attach = try guest.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    _ = try guest.expectResult(attach);
    const theirs = try guest.awaitPermission();
    try testing.expectEqualStrings(mine.call, theirs.call);

    try guest.choose(theirs.id, "once");
    const withdrawn = try host.awaitMethod(protocol.method.cancel_request);
    const cancel = try rpc.parse(protocol.CancelRequest, host.arena.allocator(), withdrawn.params);
    try testing.expect(mine.id.eql(rpc.Id.from(cancel.requestId).?));
    try testing.expectEqual(protocol.StopReason.end_turn, try host.stopReason(prompted));
}

test "a slow connection keeps only the newest consecutive preview status" {
    var agent: Agent = undefined;
    agent.allocator = testing.allocator;
    agent.io = testing.io;
    var connection: Connection = .{ .agent = &agent, .input = undefined, .output = undefined, .lines = .init(testing.allocator) };
    defer connection.lines.deinit();
    defer {
        for (connection.outbox.items) |line| testing.allocator.free(line);
        connection.outbox.deinit(testing.allocator);
    }

    connection.pushLine("earlier preview", true);
    connection.pushLine("latest preview", true);
    connection.push("transcript update");
    connection.pushLine("another preview", true);
    connection.pushLine("last preview", true);
    connection.push("settled status");
    const expected = [_][]const u8{ "latest preview", "transcript update", "last preview", "settled status" };
    try testing.expectEqual(expected.len, connection.outbox.items.len);
    var bytes: usize = 0;
    for (expected, connection.outbox.items) |want, actual| {
        try testing.expectEqualStrings(want, actual);
        bytes += want.len;
    }
    try testing.expectEqual(bytes, connection.outbox_bytes);
}

test "running Bash streams both previews, includes them on attach, then settles with the normal result" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const host = try fixture.connect();
    defer host.close();
    try host.initialize(true);
    const session = (try host.open(fixture.project)).sessionId;
    const prompted = try host.prompt(session,
        \\run: printf 'first\n'; while [[ ! -e proceed ]]; do sleep .02; done;
        \\printf 'second\n' >&2; while [[ ! -e finish ]]; do sleep .02; done; printf tail
    );
    try host.choose((try host.awaitPermission()).id, "once");

    const Waiting = struct {
        stream: enum { stdout, stderr, settled },
        fn matches(self: @This(), status: synth.Status) bool {
            if (self.stream == .settled) return status.tool_previews == null;
            const previews = status.tool_previews orelse return false;
            for (previews) |preview| {
                const text = switch (self.stream) {
                    .stdout => preview.output.stdout,
                    .stderr => preview.output.stderr,
                    .settled => unreachable,
                };
                if (text.len != 0) return true;
            }
            return false;
        }
    };
    const first = try host.awaitStatus(Waiting{ .stream = .stdout });
    try testing.expectEqual(Loop.State.running_tools, first.state);
    const preview = first.tool_previews.?[0];
    try testing.expectEqual(@as(usize, 0), preview.index);
    try testing.expectEqualStrings("first\n", preview.output.stdout);
    try testing.expectEqualStrings("", preview.output.stderr);

    const guest = try fixture.connect();
    defer guest.close();
    try guest.initialize(true);
    const attach = try guest.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    const attached = try guest.awaitMethod(synth.method.snapshot);
    const snapshot = try rpc.parse(synth.Snapshot, guest.arena.allocator(), attached.params);
    _ = try guest.expectResult(attach);
    try testing.expectEqual(first.pending_seq, snapshot.status.pending_seq);
    try testing.expectEqualStrings(preview.output.stdout, snapshot.status.tool_previews.?[0].output.stdout);
    const running = snapshot.messages[snapshot.messages.len - 1].tool_calls[0];
    try testing.expectEqual(Conversation.ToolCall.Status.running, running.status);
    try testing.expect(running.result == null);

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "project/proceed", .data = "" });
    const second = try guest.awaitStatus(Waiting{ .stream = .stderr });
    try testing.expectEqual(Loop.State.running_tools, second.state);
    try testing.expectEqualStrings("first\n", second.tool_previews.?[0].output.stdout);
    try testing.expectEqualStrings("second\n", second.tool_previews.?[0].output.stderr);

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "project/finish", .data = "" });
    while (true) {
        const message = try guest.awaitMethod(synth.method.updated);
        const update = try rpc.parse(synth.Appended, guest.arena.allocator(), message.params);
        if (update.message.seq != first.pending_seq) continue;
        const call = update.message.tool_calls[0];
        if (!call.status.isSettled()) continue;
        try testing.expectEqual(Conversation.ToolCall.Status.ok, call.status);
        try testing.expectEqualStrings("first\ntail\nsecond\n", call.result.?);
        break;
    }
    _ = try guest.awaitStatus(Waiting{ .stream = .settled });
    try testing.expectEqual(protocol.StopReason.end_turn, try host.stopReason(prompted));
}

test "a session another process hosts is not taken up here, and is listed live" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const session = (try client.open(fixture.project)).sessionId;
    const prompted = try client.prompt(session, "make a note");
    try client.choose((try client.awaitPermission()).id, "once");
    _ = try client.stopReason(prompted);
    _ = try client.open(fixture.project);

    var elsewhere = try Database.init(testing.allocator, testing.io, try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.project).?, "synth.db" }));
    defer elsewhere.deinit();
    const held = try elsewhere.lockSession(session);

    const refused = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    try testing.expectEqualStrings("this session is open in another process", (try client.expectError(refused)).message);
    const asked = try client.request(protocol.method.session_list, protocol.ListSessions{ .cwd = fixture.project });
    const listed = try rpc.parse(protocol.SessionList, client.arena.allocator(), try client.expectResult(asked));
    try testing.expect(listed.sessions[0]._meta.?.synth.live);

    held.release(testing.io);
    const load = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = session, .cwd = fixture.project });
    _ = try client.expectResult(load);
}

test "an editor's session ends when the editor is cut off, never saying it is leaving" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const socket_dir = try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.project).?, "sockets" });
    fixture.agent.options.socket_dir = socket_dir;
    fixture.agent.options.detaches = false;
    const editor = try fixture.connect();
    try editor.initialize(true);
    _ = try editor.open(fixture.project);
    try testing.expect(fixture.agent.listener != null);
    editor.close();
    for (0..500) |_| {
        if (fixture.served.load(.acquire)) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(2), .awake);
    }
    try testing.expect(fixture.served.load(.acquire));
}

test "a session outlives a client cut off, and ends once the last one leaves" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const host = try fixture.connect();
    const unreachable_id = try host.request(synth.method.detach, protocol.SessionId{ .sessionId = "ses_none" });
    _ = try host.expectError(unreachable_id);
    try host.initialize(true);
    const lone = (try host.open(fixture.project)).sessionId;
    const refused = try host.request(synth.method.detach, protocol.SessionId{ .sessionId = lone });
    try testing.expectEqualStrings("nothing could reach the session once you left: it has no socket", (try host.expectError(refused)).message);

    const socket_dir = try std.fs.path.join(fixture.arena.allocator(), &.{ std.fs.path.dirname(fixture.project).?, "sockets" });
    fixture.agent.options.socket_dir = socket_dir;
    const handle = try fixture.arena.allocator().dupe(u8, (try host.open(fixture.project)).sessionId);
    host.close();

    const first = try Client.create((try sockets.reach(fixture.arena.allocator(), socket_dir, handle)).?);
    try first.initialize(true);
    _ = try first.expectResult(try first.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = handle, .cwd = fixture.project }));
    const second = try Client.create((try sockets.reach(fixture.arena.allocator(), socket_dir, handle)).?);
    try second.initialize(true);
    _ = try second.expectResult(try second.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = handle, .cwd = fixture.project }));

    first.leave(handle);
    for (0..500) |_| {
        if (fixture.agent.connectionCount() == 1) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(2), .awake);
    }
    const kept = try second.request(synth.method.rename, synth.Rename{ .sessionId = handle, .title = "still here" });
    _ = try second.expectResult(kept);
    second.leave(handle);
}

test "session list cursors page through equal timestamps and stay within their project" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const db = &fixture.db;
    const home = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, fixture.project, fixture.arena.allocator());
    const project = try db.resolveProject(home, "fixture");
    const other = try db.resolveProject("/other", "other");
    for (0..53) |_| {
        const id = try db.createSession(project, home, "fixture");
        _ = try db.appendMessage(id, 1, "user", "saved", null, 0, null);
    }
    const outside = try db.createSession(other, "/other", "fixture");
    _ = try db.appendMessage(outside, 1, "user", "other", null, 0, null);
    try db.conn.execNoArgs("UPDATE session SET updated_at = 1234");

    const client = try fixture.connect();
    defer client.close();
    try client.initialize(true);
    const arena = client.arena.allocator();
    const scope = protocol.ListSessions{ .cwd = home };
    const first = try client.request(protocol.method.session_list, scope);
    const page = try rpc.parse(protocol.SessionList, arena, try client.expectResult(first));
    try testing.expectEqual(@as(usize, 50), page.sessions.len);
    const cursor = page.nextCursor.?;
    const next = try client.request(protocol.method.session_list, protocol.ListSessions{ .cwd = home, .cursor = cursor });
    const tail = try rpc.parse(protocol.SessionList, arena, try client.expectResult(next));
    try testing.expectEqual(@as(usize, 3), tail.sessions.len);
    try testing.expect(tail.nextCursor == null);
    for (tail.sessions) |row| {
        try testing.expectEqualStrings(home, row.cwd);
        try testing.expect(std.mem.order(u8, page.sessions[49].sessionId, row.sessionId) == .gt);
    }

    const wrong_scope = try client.request(protocol.method.session_list, protocol.ListSessions{ .cursor = cursor });
    try testing.expectEqual(rpc.code.invalid_params, (try client.expectError(wrong_scope)).code);
    const all = try client.request(protocol.method.session_list, protocol.ListSessions{});
    const global = try rpc.parse(protocol.SessionList, arena, try client.expectResult(all));
    const remaining = try client.request(protocol.method.session_list, protocol.ListSessions{ .cursor = global.nextCursor.? });
    const global_tail = try rpc.parse(protocol.SessionList, arena, try client.expectResult(remaining));
    try testing.expectEqual(@as(usize, 4), global_tail.sessions.len);
}

test "project history groups checkouts and resumes only in the stored checkout" {
    const fixture = try Fixture.create();
    const client = try fixture.connect();
    defer fixture.destroy();
    defer client.close();
    const io = testing.io;
    const db = &fixture.db;
    const dir = fixture.tmp.dir;
    const a = fixture.arena.allocator();
    try dir.createDirPath(io, "project/.git/worktrees/topic");
    try dir.createDirPath(io, "topic/src");
    try dir.writeFile(io, .{ .sub_path = "project/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try dir.writeFile(io, .{ .sub_path = "topic/.git", .data = "gitdir: ../project/.git/worktrees/topic\n" });
    try dir.writeFile(io, .{ .sub_path = "project/.git/worktrees/topic/HEAD", .data = "ref: refs/heads/topic\n" });
    try dir.writeFile(io, .{ .sub_path = "project/.git/worktrees/topic/commondir", .data = "../..\n" });
    const topic = try dir.realPathFileAlloc(io, "topic", a);
    const topic_cwd = try dir.realPathFileAlloc(io, "topic/src", a);
    const main_id = try db.resolveProject(fixture.project, "project");
    const topic_id = try db.resolveProject(topic, "topic");
    const main = try db.createSessionAs(main_id, fixture.project, "fixture", "ses_main");
    const saved = try db.createSessionAs(topic_id, topic_cwd, "fixture", "ses_topic");
    _ = try db.appendMessage(main, 1, "user", "main history", null, 0, null);
    _ = try db.appendMessage(saved, 1, "user", "topic history", null, 0, null);
    try db.setTodos(saved, &.{.{ .text = "continue", .status = .pending }});
    try db.addApproval(main_id, "bash", "git notes show");
    try db.addApproval(topic_id, "bash", "git status");

    try client.initialize(true);
    const fresh = try client.open(fixture.project);
    const arena = client.arena.allocator();
    const request = try client.request(synth.method.project_history, protocol.Empty{});
    const history = try rpc.parse(synth.ProjectHistory, arena, try client.expectResult(request));
    try testing.expectEqual(@as(usize, 2), history.checkouts.len);
    try testing.expect(history.checkouts[0].repository_id != null);
    try testing.expectEqual(history.checkouts[0].repository_id, history.checkouts[1].repository_id);
    for (history.checkouts) |checkout| {
        const is_topic = std.mem.eql(u8, checkout.root, topic);
        try testing.expectEqualStrings(if (is_topic) "topic" else "main", checkout.branch.?);
        try testing.expectEqual(@as(usize, 1), checkout.sessions.len);
        try testing.expect(checkout.sessions[0].available);
        try testing.expectEqual(is_topic, checkout.sessions[0].has_open_todos);
    }

    const load = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_topic", .cwd = fixture.project });
    const resumed = try rpc.parse(synth.Snapshot, arena, (try client.awaitMethod(synth.method.snapshot)).params);
    _ = try client.expectResult(load);
    try testing.expectEqualStrings("ses_topic", resumed.sessionId);
    try testing.expectEqualStrings(topic_cwd, resumed.status.root);
    try testing.expectEqualStrings(topic, resumed.status.cwd);
    const allowed = try client.request(synth.method.approvals, protocol.SessionId{ .sessionId = "ses_topic" });
    const allowances = try rpc.parse([]const synth.Allowance, arena, try client.expectResult(allowed));
    try testing.expectEqual(@as(usize, 1), allowances.len);
    try testing.expectEqualStrings("git status", allowances[0].pattern);
    const turn = try client.prompt("ses_topic", "run: git notes show");
    try client.choose((try client.awaitPermission()).id, "deny");
    _ = try client.stopReason(turn);

    try dir.deleteTree(io, "topic/src");
    const attach = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_topic", .cwd = fixture.project });
    const attached = try rpc.parse(synth.Snapshot, arena, (try client.awaitMethod(synth.method.snapshot)).params);
    _ = try client.expectResult(attach);
    try testing.expectEqualStrings("ses_topic", attached.sessionId);
    try testing.expectEqualStrings(topic_cwd, attached.status.root);

    const fresh_request = try client.request(protocol.method.session_new, protocol.NewSession{ .cwd = fixture.project });
    const replacement = try rpc.parse(synth.Snapshot, arena, (try client.awaitMethod(synth.method.snapshot)).params);
    _ = try client.expectResult(fresh_request);
    try testing.expect(!std.mem.eql(u8, fresh.status.handle, replacement.status.handle));
    try dir.createDirPath(io, "topic/src/.git");
    const moved = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_topic", .cwd = fixture.project });
    try testing.expectEqualStrings("the session's working directory no longer belongs to its original checkout", (try client.expectError(moved)).message);
    try dir.deleteTree(io, "topic/src");
    const cwd_missing = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_topic", .cwd = fixture.project });
    try testing.expectEqualStrings("the session's working directory is missing or unavailable", (try client.expectError(cwd_missing)).message);
    try dir.deleteTree(io, "topic");
    const refresh = try client.request(synth.method.project_history, protocol.Empty{});
    const missing = try rpc.parse(synth.ProjectHistory, arena, try client.expectResult(refresh));
    try testing.expectEqual(@as(usize, 2), missing.checkouts.len);
    try testing.expectEqual(missing.checkouts[0].repository_id, missing.checkouts[1].repository_id);
    for (missing.checkouts) |checkout| {
        if (!std.mem.eql(u8, checkout.root, topic)) continue;
        try testing.expectEqual(.missing, checkout.availability);
        try testing.expect(!checkout.sessions[0].available);
    }
    const retry = try client.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = "ses_topic", .cwd = fixture.project });
    try testing.expectEqualStrings("the session's checkout is missing or unavailable", (try client.expectError(retry)).message);
    _ = try client.expectResult(try client.request(synth.method.approvals, protocol.SessionId{ .sessionId = replacement.status.handle }));
}

test "browser tools follow the prompting client and route only to its connection" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const other = try fixture.connect();
    defer other.close();
    try other.initialize(true);
    const desktop = try fixture.connect();
    var connected = true;
    defer if (connected) desktop.close();
    const hello = try desktop.request(protocol.method.initialize, protocol.Initialize{
        .protocolVersion = protocol.version,
        ._meta = .{ .synth = .{ .protocol = synth.version, .browser = true } },
    });
    _ = try desktop.expectResult(hello);
    const id = try fixture.arena.allocator().dupe(u8, (try desktop.open(fixture.project)).sessionId);
    const join = try other.request(protocol.method.session_load, protocol.LoadSession{ .sessionId = id, .cwd = fixture.project });
    _ = try other.expectResult(join);
    const stack = fixture.agent.session.?.stack;
    const initial = stack.registry.tools.count();
    for (0..2) |_| {
        const turn = try desktop.prompt(id, "inspect network");
        const call = try desktop.awaitMethod(synth.method.browser);
        try testing.expectEqualStrings("network", call.params.?.object.get("operation").?.string);
        try other.answer(call.id.?, browser.Result{ .content = "wrong client" });
        const steering = try other.prompt(id, "inspect network");
        try testing.expectEqualStrings("finish the turn first", (try other.expectError(steering)).message);
        {
            fixture.agent.mutex.lockUncancelable(testing.io);
            defer fixture.agent.mutex.unlock(testing.io);
            try testing.expect(fixture.agent.calls.contains(call.id.?.number));
        }
        try desktop.answer(call.id.?, browser.Result{ .content = "page timing" });
        try testing.expectEqual(protocol.StopReason.end_turn, try desktop.stopReason(turn));
        try testing.expectEqual(initial + @typeInfo(browser.Operation).@"enum".field_names.len, stack.registry.tools.count());
        inline for (@typeInfo(browser.Operation).@"enum".field_names) |field| {
            try testing.expect(std.mem.indexOf(u8, stack.loop.tools_json.?, "browser_" ++ field) != null);
        }
    }
    desktop.close();
    connected = false;
    for (0..500) |_| {
        if (fixture.agent.connectionCount() == 1) break;
        try std.Io.sleep(testing.io, .fromMilliseconds(10), .awake);
    } else return error.Timeout;
    const result = try stack.registry.execute(.{
        .allocator = fixture.arena.allocator(),
        .io = testing.io,
        .project_root = fixture.project,
        .reads = stack.loop.reads,
    }, "browser_network", .null);
    try testing.expect(result.is_error);
    try testing.expectEqualStrings("The Synth Desktop browser is disconnected.", result.content);
    const turn = try other.prompt(id, "make a note");
    const permission = try other.awaitPermission();
    try other.choose(permission.id, "once");
    try testing.expectEqual(protocol.StopReason.end_turn, try other.stopReason(turn));
    try testing.expectEqual(initial, stack.registry.tools.count());
    try testing.expect(std.mem.indexOf(u8, stack.loop.tools_json.?, "browser_") == null);
}
