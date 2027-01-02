//! synth's own extension to ACP, for a client that draws a session the way the
//! TUI does: whole messages as the agent holds them, a status with everything
//! the sidebar shows, and requests for what ACP has no method for. Every
//! method is `_synth/...`, which ACP sets aside for extensions, and a client
//! that never asked for them is never sent them.
//!
//! The enums borrowed from the agent - roles, states, statuses - travel by tag
//! name, so renaming or adding a tag in one of those is a breaking change.

const std = @import("std");
const testing = std.testing;

const Conversation = @import("../core/conversation.zig");
const todo = @import("../core/todo.zig");
const mcp_tools = @import("../tools/mcp.zig");
const Config = @import("../core/config.zig");
const Loop = @import("../agent/loop.zig");

/// Bumped only on a breaking change to this extension.
pub const version: u32 = 2;

/// What a client puts under `_meta.synth` on `initialize` to be sent this
/// extension, and what the agent answers with.
pub const SessionHandoff = struct {
    pub const Request = struct {
        handle: []const u8,
        action: enum { view, edit, clear } = .view,
        edited: []const u8 = "",
        expected: ?[]const u8 = null,
    };

    pub const Preview = struct {
        handle: []const u8,
        text: []const u8,
        editable: []const u8,
        revision: ?[]const u8 = null,
    };
};

pub const ProjectMemory = struct {
    sessionId: []const u8,
    action: enum { list, add, edit, forget },
    id: ?i64 = null,
    text: []const u8 = "",
};

pub const Hello = struct {
    protocol: u32,
    browser: bool = false,
};

pub const method = struct {
    pub const hooks = "_synth/hooks";
    pub const change_directory = "_synth/change_directory";
    pub const add_directory = "_synth/add_directory";
    /// Agent to client: everything about the session, after it is set up.
    pub const snapshot = "_synth/snapshot";
    pub const appended = "_synth/appended";
    /// A message already sent has changed: a call settled, a preview shrank.
    pub const updated = "_synth/updated";
    pub const stream = "_synth/stream";
    pub const status = "_synth/status";
    /// Something to tell the person: a hook refused a prompt, a command failed.
    pub const notice = "_synth/notice";
    pub const session_stopped = "_synth/session_stopped";
    pub const browser = "_synth/browser";

    /// Client to agent.
    pub const compact = "_synth/compact";
    pub const rename = "_synth/rename";
    pub const providers = "_synth/providers";
    pub const connect_provider = "_synth/connect_provider";
    pub const cancel_sign_in = "_synth/cancel_sign_in";
    pub const sign_out = "_synth/sign_out";
    pub const toggle_mcp = "_synth/toggle_mcp";
    pub const files = "_synth/files";
    pub const models = "_synth/models";
    pub const models_updated = "_synth/models_updated";
    pub const load_tool_result = "_synth/load_tool_result";
    pub const load_attachment = "_synth/load_attachment";
    pub const load_image = "_synth/load_image";
    pub const load_thinking = "_synth/load_thinking";
    pub const subagent = "_synth/subagent";
    pub const page_history = "_synth/page_history";
    pub const search = "_synth/search";
    pub const project_history = "_synth/project_history";
    pub const project_history_page = "_synth/project_history_page";
    pub const session_handoff = "_synth/session_handoff";
    pub const project_memory = "_synth/project_memory";
    /// The project's standing allowances. Answered with `[]Allowance`.
    pub const approvals = "_synth/approvals";
    /// Drop and add standing allowances. Answered with `[]Allowance`, as they
    /// then stand.
    pub const set_approvals = "_synth/set_approvals";
    /// The turns whose changes to files can be undone, newest first. Answered
    /// with `[]Checkpoint`.
    pub const checkpoints = "_synth/checkpoints";
    /// Who decides calls that would stop for approval, from now on.
    pub const set_approval_mode = "_synth/set_approval_mode";
    /// The model auto mode judges calls on, remembered for the provider; ""
    /// goes back to the configured one.
    pub const set_review_model = "_synth/set_review_model";
    /// Put back every file the turns from `seq` on changed, or with `apply`
    /// false, only say which. Answered with `[]Loop.Rewound`.
    pub const rewind = "_synth/rewind";
    /// Check the session can be attached to again over its socket, once
    /// this client has gone without leaving.
    pub const detach = "_synth/detach";
    /// A notification: this client is going on purpose. A session whose
    /// last client left this way ends; one whose last client was cut off
    /// runs on, to be attached to again.
    pub const leave = "_synth/leave";
};

pub const ProjectHistory = struct {
    checkouts: []const Checkout,

    pub const Request = struct {
        sessionId: ?[]const u8 = null,
        paginate: bool = false,
    };

    pub const Cursor = struct {
        checkout_id: i64,
        updated_at: i64,
        public_id: []const u8,
        row_id: i64,
    };

    pub const PageRequest = struct {
        root: []const u8,
        before: Cursor,
    };

    pub const Page = struct {
        root: []const u8,
        sessions: []const Session,
        next: ?Cursor = null,
    };

    pub const Availability = enum { present, missing, unavailable };

    pub const Checkout = struct {
        root: []const u8,
        repository_id: ?i64 = null,
        repository_name: []const u8,
        branch: ?[]const u8 = null,
        detached: bool = false,
        availability: Availability,
        sessions: []const Session,
        next: ?Cursor = null,
    };

    pub const Session = struct {
        handle: []const u8,
        title: []const u8,
        cwd: []const u8 = "",
        live: bool = false,
        has_open_todos: bool = false,
        available: bool = true,
    };
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,
    prepared_action: ?[]const u8 = null,
    approved_action: ?[]const u8 = null,
    status: Conversation.ToolCall.Status,
    result: ?[]const u8 = null,
    result_bytes: u64 = 0,
    elapsed_ms: ?u64 = null,

    fn copyFields(from_call: anytype, to_call: anytype) void {
        inline for (@typeInfo(ToolCall).@"struct".field_names) |field_name| {
            @field(to_call, field_name) = @field(from_call, field_name);
        }
    }

    fn toConversation(self: ToolCall) Conversation.ToolCall {
        var call: Conversation.ToolCall = .{ .id = self.id, .name = self.name, .arguments = self.arguments };
        copyFields(self, &call);
        return call;
    }
};

/// A transcript message as the agent holds it in memory: heavy bodies are
/// previews, and the byte counts say how much more there is to load.
pub const Message = struct {
    seq: u64,
    role: Conversation.Role,
    origin: Conversation.Origin = .unknown,
    text: []const u8,
    thinking: ?[]const u8 = null,
    thinking_ms: ?u64 = null,
    thinking_bytes: u64 = 0,
    tool_calls: []const ToolCall = &.{},
    tool_name: ?[]const u8 = null,
    tool_call_id: ?[]const u8 = null,
    attachments: []Conversation.Attachment = &.{},
    /// Includes images whose bodies are only available through load_image.
    image_count: u32 = 0,

    pub fn from(arena: std.mem.Allocator, msg: *const Conversation.Message) !Message {
        const calls = try arena.alloc(ToolCall, msg.tool_calls.len);
        for (msg.tool_calls, calls) |call, *out| ToolCall.copyFields(call, out);
        return .{
            .seq = msg.seq,
            .image_count = @max(msg.image_count, @as(u32, @intCast(msg.images.len))),
            .role = msg.role,
            .origin = msg.origin,
            .text = msg.displayedText(),
            .thinking = msg.thinking,
            .thinking_ms = msg.thinking_ms,
            .thinking_bytes = msg.thinking_bytes,
            .tool_calls = calls,
            .tool_name = msg.tool_name,
            .tool_call_id = msg.tool_call_id,
            .attachments = msg.attachments,
        };
    }

    /// A transcript message owning a copy of everything, `seq` kept.
    pub fn toOwned(self: Message, allocator: std.mem.Allocator) !Conversation.Message {
        const calls = try allocator.alloc(Conversation.ToolCall, self.tool_calls.len);
        defer allocator.free(calls);
        for (self.tool_calls, calls) |call, *out| out.* = call.toConversation();

        const view: Conversation.Message = .{
            .seq = self.seq,
            .image_count = self.image_count,
            .role = self.role,
            .origin = self.origin,
            .text = self.text,
            .thinking = self.thinking,
            .thinking_ms = self.thinking_ms,
            .thinking_bytes = self.thinking_bytes,
            .tool_calls = calls,
            .tool_name = self.tool_name,
            .tool_call_id = self.tool_call_id,
            .attachments = self.attachments,
        };
        return view.clone(allocator);
    }
};

pub const Directory = struct {
    pub const Source = enum { register_repo_root, slash_command };

    sessionId: []const u8,
    path: []const u8,
    source: Source = .register_repo_root,
};

/// Everything about a session that is not its transcript, sent whole whenever
/// any of it changes.
pub const Status = struct {
    cwd: []const u8 = "",
    additional_roots: []const []const u8 = &.{},
    state: Loop.State = .idle,
    /// What the session says it is doing: `Loop.label`.
    label: []const u8 = "",
    title: []const u8 = "",
    handle: []const u8 = "",
    /// The directory the session runs in, on the agent's machine.
    root: []const u8 = "",
    /// The repository holding it, and its checked-out branch.
    project: []const u8 = "",
    branch: []const u8 = "",
    agent: []const u8 = "",
    model: []const u8 = "",
    provider: []const u8 = "",
    /// The provider's catalog id.
    provider_id: []const u8 = "",
    /// Nothing usable answers the session: a turn asks for a provider first.
    provider_missing: bool = false,
    /// A ChatGPT sign-in this session started, waiting on a browser.
    sign_in: ?SignIn = null,
    signing_out: bool = false,
    /// The agent holds a ChatGPT sign-in, which `/logout` would end.
    chatgpt_signed_in: bool = false,
    context_limit: u32 = 0,
    /// Whether the model can be shown images.
    vision: bool = true,
    /// Whether the provider offers other models to switch to.
    switchable: bool = false,
    /// The reasoning effort in force, and the levels the model offers.
    effort: []const u8 = "",
    efforts: []const []const u8 = &.{},
    /// The model auto mode judges calls on, or "" for the agent's own.
    review_model: []const u8 = "",
    usage: Loop.Usage = .{},
    todos: []const todo.Item = &.{},
    /// Every configured MCP server, and where it stands.
    mcp: []const mcp_tools.Status = &.{},
    /// The message whose tool calls are being decided or run, and the call
    /// waiting on a decision, if one is.
    pending_seq: ?u64 = null,
    pending_call: ?u32 = null,
    /// What the tool waiting on a decision does, for the person deciding.
    pending_description: []const u8 = "",
    /// What "allow always" on that call could store, narrowest first.
    pending_proposals: []const Loop.Proposal = &.{},
    /// Who decides calls that would stop for approval.
    approval_mode: Config.Approvals = .ask,
    /// What each running call last said it was doing, by index into the
    /// pending message's calls.
    notes: []const []const u8 = &.{},
    /// Live output for calls of `pending_seq`, never part of the transcript.
    tool_previews: ?[]const Loop.ToolPreview = null,
    /// Prompts typed while busy, waiting for the next step.
    steering: []const []const u8 = &.{},
    outcome: ?Loop.Outcome = null,
    /// The request streaming right now, as `Stream.request` numbers it.
    request: ?u64 = null,
    /// Turns finished so far, so a client can tell a new ending from one it
    /// has already seen.
    finished: u64 = 0,
};

pub const SignIn = struct {
    url: []const u8,
    /// Where the browser is sent back to, on the agent's machine.
    port: u16,
    user_code: []const u8 = "",
};

/// A provider in the catalog, as the agent has it.
pub const ProviderState = struct {
    id: []const u8,
    host: []const u8,
    /// It has what it needs: a key, or a sign-in.
    connected: bool = false,
    /// The one the session answers through.
    active: bool = false,
};

/// What the in-flight request has streamed so far, or since the last event.
pub const Stream = struct {
    /// Which request this is. A new number starts a new stream.
    request: u64,
    thinking: []const u8 = "",
    text: []const u8 = "",
    /// The model has moved on from thinking to its answer.
    closed: bool = false,
};

/// A skill the agent offers. Its instructions stay there: a prompt of
/// `/id args` runs it.
pub const Skill = struct {
    id: []const u8,
    name: []const u8 = "",
    description: []const u8 = "",
    dir: []const u8 = "",
};

pub const Skills = struct {
    found: []const Skill = &.{},
    /// Every directory the agent looked in.
    looked_in: []const []const u8 = &.{},
};

pub const Snapshot = struct {
    sessionId: []const u8,
    status: Status,
    /// The tail of the transcript, oldest first.
    messages: []const Message,
    /// Messages before the first one here, still in the database.
    dropped: u64 = 0,
    stream: ?Stream = null,
    skills: Skills = .{},
};

/// What `session/list` adds about a stored session.
pub const Stored = struct {
    messages: u64 = 0,
    /// Milliseconds since the epoch.
    updated_at: i64 = 0,
    /// Hosted by a process right now, so it is attached to rather than
    /// loaded.
    live: bool = false,
};

/// What a subagent said: its transcript, oldest first.
pub const Transcript = struct {
    /// Still running, so this is how far it has got.
    live: bool = false,
    messages: []const Message = &.{},
};

/// A model the agent's provider offers.
pub const Offered = struct {
    name: []const u8,
    /// The provider offering it, and its catalog id.
    provider: []const u8 = "",
    provider_id: []const u8 = "",
    /// Reasoning effort levels, mildest first; empty when there is no choice.
    efforts: []const []const u8 = &.{},
    /// The level it runs at if chosen: the last one chosen, or its default.
    effort: []const u8 = "",
};

pub const Models = struct {
    offered: []const Offered = &.{},
    /// Models this project has used, most recently first.
    recent: []const []const u8 = &.{},
    pending: usize = 0,
};

pub const ModelsUpdate = struct {
    sessionId: []const u8,
    models: Models,
};

/// A message matching a search, in the session's project.
pub const Hit = struct {
    handle: []const u8,
    title: []const u8 = "",
    role: []const u8,
    excerpt: []const u8,
};

/// What `session/set_config_option` for the model may say besides the model:
/// the effort to run it at, and the provider offering it when that is not
/// the one in use.
pub const SetModel = struct {
    effort: ?[]const u8 = null,
    provider: ?[]const u8 = null,
};

/// Notification params, each naming its session as ACP's do.
pub const Appended = struct { sessionId: []const u8, message: Message };
pub const StreamUpdate = struct { sessionId: []const u8, stream: Stream };
pub const StatusUpdate = struct { sessionId: []const u8, status: Status };
pub const Notice = struct { sessionId: []const u8, text: []const u8 };

/// Request params.
pub const Rename = struct { sessionId: []const u8, title: []const u8 };
pub const ConnectProvider = struct {
    sessionId: []const u8,
    provider: []const u8,
    host: ?[]const u8 = null,
    key: ?[]const u8 = null,
    activate: bool = true,
};
pub const SignOutProvider = struct { sessionId: []const u8, provider: ?[]const u8 = null };
pub const ToggleMcp = struct { sessionId: []const u8, name: []const u8 };
pub const ListModels = struct { sessionId: []const u8, recent: u32 = 5 };
pub const LoadToolResult = struct { sessionId: []const u8, seq: u64, call: u32 };
pub const LoadImage = struct { sessionId: []const u8, seq: u64, index: u32 };
pub const LoadAttachment = struct { sessionId: []const u8, seq: u64, index: u32 };
pub const LoadThinking = struct { sessionId: []const u8, seq: u64 };
pub const Subagent = struct { sessionId: []const u8, seq: u64, call: u32 };
pub const PageHistory = struct { sessionId: []const u8, before_seq: u64, limit: u32 = 50 };
pub const Search = struct { sessionId: []const u8, query: []const u8, limit: u32 = 20 };

/// A standing "allow always": the tool, and the pattern it covers.
pub const Allowance = struct {
    tool: []const u8,
    pattern: []const u8,
};

/// A prompt that began a turn, and how many files it checkpointed.
pub const Checkpoint = struct {
    seq: u64,
    prompt: []const u8,
    files: u32,
};

pub const RewindMode = enum {
    files,
    conversation,
    both,

    pub fn restoresFiles(self: RewindMode) bool {
        return self != .conversation;
    }

    pub fn dropsConversation(self: RewindMode) bool {
        return self != .files;
    }
};

pub const RewindRevision = struct { generation: u64, next_seq: u64 };

pub const Rewind = struct {
    sessionId: []const u8,
    seq: u64,
    apply: bool = false,
    mode: RewindMode = .files,
    revision: ?RewindRevision = null,
};

pub const RewindFile = struct { path: []const u8, removed: bool, changed: bool };

pub const RewindResult = struct {
    files: []const RewindFile,
    has_state: bool,
    revision: RewindRevision,
    prompt: ?[]const u8 = null,
};

pub const SetApprovalMode = struct { sessionId: []const u8, mode: Config.Approvals };

pub const SetReviewModel = struct { sessionId: []const u8, model: []const u8 };

pub const SetApprovals = struct {
    sessionId: []const u8,
    remove: []const Allowance = &.{},
    add: []const Allowance = &.{},
};

test "a message survives the wire and comes back owned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var convo: Conversation = .init(testing.allocator);
    defer convo.deinit();
    var calls = [_]Conversation.ToolCall{.{ .id = "c0", .name = "read", .arguments = "{}", .status = .ok, .result = "body", .result_bytes = 9000, .started_ms = 100 }};
    var attachments = [_]Conversation.Attachment{.{ .path = "a.zig", .content = "const a = 1;" }};
    const original = try convo.append(.{ .role = .assistant, .text = "done", .thinking = "why", .tool_calls = &calls, .attachments = &attachments });

    var out: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(try Message.from(arena, original), .{ .emit_null_optional_fields = false }, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"started_ms\"") == null);
    const parsed = try std.json.parseFromSliceLeaky(Message, arena, out.written(), .{});
    var owned = try parsed.toOwned(testing.allocator);
    defer owned.deinit(testing.allocator);

    try testing.expectEqual(original.seq, owned.seq);
    try testing.expectEqualStrings("why", owned.thinking.?);
    try testing.expectEqualStrings("body", owned.tool_calls[0].result.?);
    try testing.expectEqual(@as(u64, 9000), owned.tool_calls[0].result_bytes);
    try testing.expectEqualStrings("const a = 1;", owned.attachments[0].content);
    try testing.expectError(error.MissingField, std.json.parseFromSliceLeaky(ToolCall, arena,
        \\{"id":"c0","name":"read","arguments":"{}"}
    , .{}));
}

pub const Hooks = struct {
    sessionId: []const u8,
    action: @import("../core/hook_store.zig").Action = .list,
    id: []const u8 = "",
};
