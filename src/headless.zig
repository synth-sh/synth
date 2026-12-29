//! One headless turn, printing each step: `synth run`.

const std = @import("std");

const pkg = @import("pkg");

const Hooks = @import("core/hooks.zig");
const Conversation = @import("core/conversation.zig");
const Stack = @import("agent/stack.zig");
const Auth = @import("core/auth.zig");
const chatgpt_auth = @import("provider/chatgpt_auth.zig");
const mcp = @import("mcp");

const Config = @import("core/config.zig");
const Database = @import("core/database.zig");
const McpStore = @import("core/mcp_store.zig");
const humanize = @import("core/humanize.zig");
const catalog = @import("provider/catalog.zig");
const Backend = @import("provider/backend.zig");
const terminal = @import("terminal_output.zig");

const dim = terminal.dim;
const green = "\x1b[32m";
const yellow = "\x1b[33m";
const red = "\x1b[31m";
const reset = terminal.reset;

/// One headless turn: same loop and provider as the TUI, printing to stdout.
pub fn run(init: std.process.Init, options: @import("cli.zig").Command.Run) !void {
    const prompt = options.message;
    const allow_mutating = options.allow;
    const io = init.io;
    const allocator = init.gpa;

    var buffer: [4096]u8 = undefined;
    var stdout_file: std.Io.File = .stdout();
    var stdout = stdout_file.writer(io, &buffer);
    const out = &stdout.interface;

    var config = try Config.open(allocator, io, init.environ_map);
    defer config.deinit();

    var auth = try Auth.open(allocator, io, init.environ_map);
    defer auth.deinit();
    const chatgpt = try chatgpt_auth.Store.openDefault(allocator, io, init.environ_map);
    defer chatgpt.destroy();

    var db = try Database.init(allocator, io, config.database_path);
    defer db.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const active = try catalog.resolve(arena_state.allocator(), &db, &config, &auth);

    const arena = arena_state.allocator();
    var fresh: [Database.public_id_bytes]u8 = undefined;
    const handle = options.session orelse db.newPublicId(&fresh);
    const lock = try db.lockSession(handle);
    defer lock.release(io);
    const id = if (options.session != null) try db.sessionByHandle(handle) orelse return error.UnknownSession else null;
    const checkout = if (id) |stored| try db.sessionCheckout(stored, arena) else null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (id) |stored| try db.sessionCwd(stored, arena) else path_buf[0..try std.process.currentPath(io, &path_buf)];

    const mcp_auth_path = try Config.defaultMcpAuthPath(allocator, init.environ_map);
    defer allocator.free(mcp_auth_path);

    const mcp_store = try McpStore.open(allocator, io, config.database_path, mcp_auth_path);
    defer mcp_store.close();
    var mcp_auth = mcp_store.load() catch mcp.Auth.init(allocator);
    defer mcp_auth.deinit();

    var backend: Backend = .init(active.entry.kind, .{
        .allocator = allocator,
        .io = io,
        .host = active.host,
        .label = active.entry.label,
        .model = active.model,
        .api_key = active.api_key,
        .want_think = config.think,
        .num_ctx = config.num_ctx,
        .debug_log = config.debug_log,
        .chatgpt = chatgpt,
        .copilot_integration_id = config.copilot_integration_id,
    });
    defer backend.deinit();

    if (config.model_requests.agent != null) {
        try backend.startWithoutProbe();
    } else {
        try backend.start();
        backend.ensureModel() catch {};
    }

    const stack = try Stack.create(allocator, io, .{
        .config = &config,
        .provider = backend.provider(),
        .backend = &backend,
        .provider_id = active.entry.id,
        .cwd = cwd,
        .expected_project_root = checkout,
        .home = init.environ_map.get("HOME"),
        .db = &db,
        .mcp_auth = &mcp_auth,
        .mcp_stderr = .inherit,
    });
    defer stack.destroy();
    const loop = &stack.loop;
    loop.stream_display = false;
    const convo = &stack.convo;
    const runner = &stack.runner;
    if (id) |stored| {
        try loop.resumeSession(stored, 100);
    } else {
        loop.session_public_id = handle;
    }
    if (!allow_mutating) loop.setApprovals(.ask);
    const started = loop.approvals;

    try out.print("{s}provider{s} {s}  {s}root{s} {s}\n", .{
        dim, reset, loop.provider.name, dim, reset, stack.project.root,
    });
    try out.print("{s}tools{s} {d} registered, mutating tools {s}\n", .{
        dim,
        reset,
        stack.registry.tools.count(),
        if (!allow_mutating) "denied (pass --allow to enable)" else if (started == .auto) "judged by auto mode" else "ALLOWED",
    });

    const mcp_report = try stack.mcp_host.report(allocator);
    defer allocator.free(mcp_report);
    if (mcp_report.len > 0) {
        try out.print("{s}mcp{s} {s}\n", .{ dim, reset, mcp_report });
    }
    try out.print("{s}safe commands{s} {s}\n\n", .{
        dim,
        reset,
        if (config.auto_approve_safe_commands) "run without asking" else "off",
    });
    try terminal.writeTranscriptLine(out, "you", prompt);
    try out.flush();

    var printed = convo.next_seq;
    try loop.submit(prompt, .{});
    while (loop.isBusy() or runner.busy()) {
        _ = try runner.poll();
        _ = try loop.poll();

        if (loop.isBusy()) {
            if (loop.takeHookNotice()) |notice| {
                defer allocator.free(notice);
                try out.print("{s}  ! {s}{s}\n", .{ yellow, notice, reset });
                try out.flush();
            }
        }

        if (loop.state == .awaiting_approval) {
            const call = loop.pendingCall().?;
            try out.print("{s}  ? approve {s}{s}{s} {s}\n", .{
                yellow, terminal.bold, call.name, reset, call.arguments,
            });
            try out.flush();
            switch (answer(allow_mutating, started, loop.approvals)) {
                .approve => try loop.decideHeadless(true),
                .refuse => try loop.decideHeadless(false),
                .stop => {
                    try out.print("{s}stopping: auto mode blocked too many calls{s}\n", .{ red, reset });
                    try out.flush();
                    try loop.cancel();
                },
            }
            continue;
        }

        printed = try report(out, convo, printed);
        std.Io.sleep(io, .fromMilliseconds(20), .real) catch {};
    }
    if (loop.takeHookNotice()) |notice| {
        defer allocator.free(notice);
        try out.print("{s}hook notice{s} {s}\n", .{ red, reset, notice });
        try out.flush();
        if (loop.outcome == .failed) return error.HookRejected;
        if (loop.steps == 0) return error.HookRejected;
        return;
    }
    _ = try report(out, convo, printed);
    if (loop.outcome == .failed) return error.RunFailed;

    try out.print("\n{s}{d} messages, {d} model calls{s}\n", .{ dim, convo.messages.items.len, loop.steps, reset });
    try out.flush();
}

const Answer = enum { approve, refuse, stop };

/// What a run says to a call that waits on a person, of whom there is none.
/// `--allow` answers for one only in the mode the run started in when that is
/// asking: under auto mode what the judge passes on is refused, and its
/// handing decisions back after repeated blocks ends the run.
fn answer(allow_mutating: bool, started: Config.Approvals, now: Config.Approvals) Answer {
    if (started == .auto) return if (now == .auto) .refuse else .stop;
    return if (allow_mutating) .approve else .refuse;
}

test "a headless run answers for a person only where --allow says it may" {
    try std.testing.expectEqual(Answer.refuse, answer(false, .ask, .ask));
    try std.testing.expectEqual(Answer.approve, answer(true, .ask, .ask));
    try std.testing.expectEqual(Answer.approve, answer(true, .all, .all));
    try std.testing.expectEqual(Answer.refuse, answer(true, .auto, .auto));
    try std.testing.expectEqual(Answer.stop, answer(true, .auto, .ask));
}

/// Print any messages added since last time. Returns the new watermark.
fn report(out: *std.Io.Writer, convo: *Conversation, from: u64) !u64 {
    for (convo.messages.items) |msg| {
        if (msg.seq < from) continue;
        switch (msg.role) {
            .user, .system => {},
            .summary => try out.print("{s}  {s}{s}\n", .{ dim, msg.text, reset }),
            .assistant => {
                if (msg.thinking_ms) |ms| {
                    var buffer: [humanize.duration_bytes]u8 = undefined;
                    try out.print("{s}  · thought {s}{s}\n", .{ dim, humanize.duration(&buffer, ms), reset });
                }
                if (msg.displayedText().len > 0) {
                    try terminal.writeTranscriptLine(out, pkg.name, msg.displayedText());
                }
                for (msg.tool_calls) |call| {
                    const colour = switch (call.status) {
                        .ok => green,
                        .failed, .rejected => red,
                        else => yellow,
                    };
                    try out.print("{s}  ◐ {s}{s} {s}{s}\n", .{
                        colour, call.name, reset, dim, call.arguments,
                    });
                }
            },
            .tool => {
                const preview = firstLine(msg.text);
                try out.print("{s}    ↳ {s}{s}\n", .{ dim, preview, reset });
            },
        }
    }
    try out.flush();
    return convo.next_seq;
}

fn firstLine(text: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..@min(end, 160)];
}
