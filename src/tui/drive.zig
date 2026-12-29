//! The TUI, driving a session an ACP agent hosts.

const builtin = @import("builtin");
const std = @import("std");

const pkg = @import("pkg");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;

const Connection = @import("../acp/connection.zig");
const Mirror = @import("../acp/mirror.zig");
const sockets = @import("../acp/sockets.zig");
const Config = @import("../core/config.zig");
const Database = @import("../core/database.zig");
const tui_app = @import("app.zig");
const tui_bell = @import("bell.zig");
const tui_commands = @import("commands.zig");
const editor = @import("editor.zig");
const Input = @import("input.zig");
const Model = @import("model.zig");
const themes = @import("themes.zig");

pub const Options = struct {
    /// Switch the session to this model once it is open.
    model: ?[]const u8 = null,
    /// Attach to a session another process hosts on its socket here. Off
    /// when sessions are reached through a host's bridge, which does that
    /// at its end.
    attach_here: bool = true,
    offer_projects: bool = false,
};

/// How a TUI left its session.
pub const Left = struct {
    /// Its handle, in the process arena: `/sessions` may have moved the TUI
    /// on from the one it started on.
    handle: []const u8,
    /// It has anything in it worth coming back to.
    spoken: bool,
    /// It is still running.
    detached: bool,
};

/// Run the TUI on `target`, taking `connection` over, or the connection to
/// whichever process hosts it. Null, having said why, when the session could
/// not be opened.
pub fn drive(
    init: std.process.Init,
    connection: *Connection,
    host: []const u8,
    target: Mirror.Target,
    options: Options,
) !?Left {
    const io = init.io;
    const allocator = init.gpa;
    var handed = false;
    defer if (!handed) connection.close();

    var config = try Config.open(allocator, io, init.environ_map);
    defer config.deinit();
    var db: ?Database = Database.init(allocator, io, config.database_path) catch null;
    defer if (db) |*settings| settings.deinit();
    if (db) |*settings| {
        var buffer: [64]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        _ = themes.apply(settings.setting(fixed.allocator(), "theme") catch "");
    }

    const model = try allocator.create(Model);
    defer allocator.destroy(model);
    model.* = .{
        .io = io,
        .allocator = allocator,
        .conversation = .init(allocator),
        .input = Input.init(allocator),
        .cwd = try allocator.dupe(u8, ""),
        .cwd_display = try allocator.dupe(u8, host),
        .environ = init.environ_map,
        .bell = config.bell,
        .prune_policy = config.prune,
        .db = if (db) |*settings| settings else null,
        .startup_model = options.model,
    };

    var failure: Connection.Diagnostic = .{};
    const socket_dir = if (options.attach_here) try sockets.dir(init.arena.allocator(), init.environ_map) else null;
    handed = true;
    const mirror = Mirror.open(allocator, io, connection, &model.conversation, host, socket_dir, target, &failure) catch |err| {
        model.conversation.deinit();
        model.input.deinit();
        allocator.free(model.cwd);
        allocator.free(model.cwd_display);
        if (err != error.Refused and err != error.ConnectionLost) return err;
        try complain(io, if (failure.message.len > 0) failure.message else "the agent did not answer");
        return null;
    };
    model.mirror = mirror;

    var buffer: [1024]u8 = undefined;
    var app: vxfw.App = try .init(io, allocator, init.environ_map, &buffer);
    defer app.deinit();
    model.app = &app;

    try tui_app.wire(model);
    defer model.deinit();
    tui_bell.askForFocusReports(&app);
    defer tui_bell.stopFocusReports(&app);
    if (options.offer_projects and mirror.started_fresh) {
        try mirror.listProjects(true);
    } else try tui_commands.finishStartup(model);

    while (true) {
        try app.run(tui_app.widget(model), .{});
        if (!model.edit_requested) break;
        model.edit_requested = false;

        // vxfw owns the input reader; only returning from run stops it.
        tui_bell.stopFocusReports(&app);
        try app.vx.resetState(app.tty.writer());
        if (builtin.os.tag != .windows and !builtin.is_test) {
            try std.posix.tcsetattr(app.tty.fd.handle, .FLUSH, app.tty.termios);
        }

        if (model.sessions.preview_open) {
            try editHandoff(model, init.environ_map);
        } else {
            try editDraft(model, init.environ_map);
        }

        if (builtin.os.tag != .windows and !builtin.is_test) {
            _ = try vaxis.Tty.makeRaw(app.tty.fd.handle);
        }
        tui_bell.askForFocusReports(&app);
        app.vx.queueRefresh();
    }
    return .{
        .handle = try init.arena.allocator().dupe(u8, mirror.status.handle),
        .spoken = mirror.spoken,
        .detached = mirror.detached,
    };
}

fn editHandoff(model: *Model, environ: *std.process.Environ.Map) !void {
    const preview = model.sessions.preview orelse return;
    const edited = editor.edit(model.allocator, model.io, environ, preview.editable) catch |err| {
        if (err == error.OutOfMemory) return err;
        model.editor_notice = switch (err) {
            editor.Error.NoEditor => "Set $EDITOR to edit a handoff",
            editor.Error.EditorFailed => "The editor exited without saving",
            else => "Could not edit the handoff",
        };
        return;
    };
    defer model.allocator.free(edited);
    if (std.mem.eql(u8, preview.editable, edited)) return;
    const request = model.sessions.changePreview(.edit, edited) orelse return;
    model.mirror.sessionHandoff(request.ticket, request.request) catch |err| {
        model.sessions.preview_ticket = null;
        if (err == error.OutOfMemory) return err;
        model.editor_notice = "Could not save the handoff";
    };
}

fn editDraft(model: *Model, environ: *std.process.Environ.Map) !void {
    const edited = editor.edit(model.allocator, model.io, environ, model.input.text.items) catch |err| {
        model.editor_notice = switch (err) {
            editor.Error.NoEditor => "Set $EDITOR to compose a prompt outside synth",
            editor.Error.EditorFailed => "The editor exited without saving",
            else => "Could not open the editor",
        };
        return;
    };
    defer model.allocator.free(edited);

    model.input.clear();
    try model.input.insertText(edited);
    try model.followDraft();
}

/// How to come back to the session just left: on `host` through its
/// bridge, or here when null.
pub fn sayFarewell(io: std.Io, host: ?[]const u8, left: Left) !void {
    var buffer: [512]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buffer);
    const name = pkg.name;
    if (host) |remote| {
        if (left.detached) {
            try out.interface.print("\nSession {s} is still running on {s}\n", .{ left.handle, remote });
        } else {
            try out.interface.print("\nSession {s}\n", .{left.handle});
        }
        try out.interface.print("  {s} remote connect {s} {s}   {s}\n", .{
            name,
            remote,
            left.handle,
            if (left.detached) "attach to it" else "resume it",
        });
    } else if (left.detached) {
        try out.interface.print(
            \\
            \\Session {1s} is still running
            \\  {0s} --session {1s}   attach to it from anywhere
            \\
        , .{ name, left.handle });
    } else {
        try out.interface.print(
            \\
            \\Session {1s}
            \\  {0s} --continue               resume it here
            \\  {0s} --session {1s}   resume it from anywhere
            \\
        , .{ name, left.handle });
    }
    try out.interface.flush();
}

fn complain(io: std.Io, message: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var out = std.Io.File.stderr().writer(io, &buffer);
    try out.interface.print("{s}\n", .{message});
    try out.interface.flush();
}
