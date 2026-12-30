const std = @import("std");
const redact = @import("redact.zig");
const Conn = @import("zqlite").Conn;

pub const max_text = 512;
pub const max_paths = 8;
pub const max_path = 256;
pub const recall_budget = 2048;
const saved_prefix = "Saved project memory #";
const undo_hint = ". Undo: /memory undo ";

pub fn savedText(a: std.mem.Allocator, id: i64) ![]u8 {
    return std.fmt.allocPrint(a, saved_prefix ++ "{d}" ++ undo_hint ++ "{d}", .{ id, id });
}

pub fn savedId(result: []const u8) ?i64 {
    const line = result[0 .. std.mem.indexOfScalar(u8, result, '\n') orelse result.len];
    if (!std.mem.startsWith(u8, line, saved_prefix)) return null;
    const tail = line[saved_prefix.len..];
    const split = std.mem.indexOf(u8, tail, undo_hint) orelse return null;
    if (!eql(tail[0..split], tail[split + undo_hint.len ..])) return null;
    const id = std.fmt.parseInt(i64, tail[0..split], 10) catch return null;
    return if (id > 0) id else null;
}
pub const Kind = enum { manual, command, decision, gotcha };

pub const Proposal = struct {
    kind: Kind,
    text: []const u8 = "",
    message: i64,
    call: ?i64 = null,
    paths: []const []const u8 = &.{},
};

pub const Snapshot = struct {
    commit: ?[]const u8,
    paths: []const Path,

    const Path = struct { name: []const u8, digest: ?Digest };
    const Digest = [32]u8;

    pub fn capture(a: std.mem.Allocator, io: std.Io, root: []const u8, paths: []const []const u8) !Snapshot {
        if (paths.len > max_paths) return error.InvalidMemoryPath;
        const entries = try a.alloc(Path, paths.len);
        for (paths, entries) |path, *entry| {
            if (path.len == 0 or path.len > max_path or std.fs.path.isAbsolute(path) or
                std.mem.indexOfAny(u8, path, "\\\x00") != null or !(try safeText(a, path))) return error.InvalidMemoryPath;
            var parts = std.mem.splitScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (part.len == 0 or eql(part, ".") or eql(part, "..") or eql(part, ".git")) return error.InvalidMemoryPath;
            }
            entry.* = .{ .name = path, .digest = fingerprint(a, io, root, path) };
        }
        return .{ .commit = head(a, io, root), .paths = entries };
    }

    pub fn stale(self: Snapshot, a: std.mem.Allocator, io: std.Io, root: []const u8, commit: ?[]const u8) bool {
        if (self.paths.len == 0) return !eql(self.commit orelse return true, commit orelse return true);
        for (self.paths) |path| {
            const before = path.digest orelse return true;
            const after = fingerprint(a, io, root, path.name) orelse return true;
            if (!std.mem.eql(u8, &before, &after)) return true;
        }
        return false;
    }

    pub fn head(a: std.mem.Allocator, io: std.Io, root: []const u8) ?[]const u8 {
        const dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return null;
        defer dir.close(io);
        _ = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch return null;
        const out = std.process.run(a, io, .{
            .argv = &.{ "git", "rev-parse", "--verify", "HEAD" },
            .cwd = .{ .dir = dir },
            .stdout_limit = .limited(128),
            .stderr_limit = .limited(4096),
        }) catch return null;
        if (out.term != .exited or out.term.exited != 0) return null;
        const commit = std.mem.trimEnd(u8, out.stdout, "\r\n");
        if (commit.len != 40 and commit.len != 64) return null;
        for (commit) |byte| if (!std.ascii.isHex(byte)) return null;
        return commit;
    }

    fn fingerprint(a: std.mem.Allocator, io: std.Io, root: []const u8, path: []const u8) ?Digest {
        const cwd = std.Io.Dir.cwd();
        const dir = cwd.openDir(io, root, .{}) catch return null;
        defer dir.close(io);
        const canonical = dir.realPathFileAlloc(io, ".", a) catch return null;
        const resolved = dir.realPathFileAlloc(io, path, a) catch return null;
        const expected = std.fs.path.join(a, &.{ canonical, path }) catch return null;
        if (!eql(expected, resolved)) return null;
        const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        if (stat.kind != .file) return null;
        const data = dir.readFileAlloc(io, path, a, .limited(1024 * 1024)) catch return null;
        defer a.free(data);
        var digest: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        return digest;
    }
};

pub const Note = struct {
    id: i64,
    kind: Kind,
    body: []const u8,
    snapshot: Snapshot,
    session: ?[]const u8,
    message: ?i64,
    call: ?i64,

    pub fn formatSource(self: Note, out: *std.Io.Writer) !void {
        const session = self.session orelse return out.writeAll("source unavailable");
        try out.print("session {s}", .{session});
        if (self.message) |seq| try out.print(", message {d}", .{seq});
        if (self.call) |index| try out.print(", tool call {d}", .{index});
    }
};

pub fn available(conn: Conn, project: i64) !bool {
    const row = try conn.row("SELECT repository_id FROM project WHERE id = ? AND repository_id IS NOT NULL", .{project}) orelse return false;
    defer row.deinit();
    return true;
}

pub const Location = struct { root: []const u8, command_dir: []const u8 = "" };

pub fn add(conn: Conn, a: std.mem.Allocator, io: std.Io, session: i64, location: Location, proposal: Proposal) !i64 {
    var message_id: ?i64 = null;
    var call_id: ?i64 = null;
    var text = proposal.text;
    if (proposal.kind != .manual) {
        if (proposal.kind == .command and proposal.call == null) return error.MemoryCallRequired;
        const row = try conn.row("SELECT id, role, origin FROM message WHERE session_id = ? AND seq = ?", .{ session, proposal.message }) orelse return error.MemoryMessageNotFound;
        defer row.deinit();
        message_id = row.int(0);
        if (proposal.call) |index| {
            if (proposal.kind == .decision) return error.MemoryHumanMessageRequired;
            if (!eql(row.text(1), "assistant")) return error.MemoryAssistantMessageRequired;
            const call = try conn.row("SELECT id, name, arguments, status FROM tool_call WHERE message_id = ? AND seq = ?", .{ message_id, index }) orelse return error.MemoryCallNotFound;
            defer call.deinit();
            const status = call.text(3);
            if (eql(status, "pending") or eql(status, "running")) return error.MemoryCallUnsettled;
            if (!eql(status, "ok")) return error.MemoryCallUnsuccessful;
            call_id = call.int(0);
            if (proposal.kind == .command) {
                if (!eql(call.text(1), "bash")) return error.MemoryBashRequired;
                const args = std.json.parseFromSliceLeaky(struct { command: []const u8 }, a, call.text(2), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return error.MemoryCommandUnavailable,
                };
                text = if (location.command_dir.len == 0)
                    try std.fmt.allocPrint(a, "Verified command: {s}", .{args.command})
                else
                    try std.fmt.allocPrint(a, "Verified command (from {s}): {s}", .{ location.command_dir, args.command });
            } else if (!eql(call.text(1), "read") and !eql(call.text(1), "bash")) return error.MemoryReadOrBashRequired;
        } else if (!eql(row.text(1), "user") or !eql(row.text(2), "human")) return error.MemoryHumanMessageRequired;
    }
    text = try clean(a, text);
    const snapshot = try Snapshot.capture(a, io, location.root, proposal.paths);
    const encoded = try std.json.Stringify.valueAlloc(a, snapshot, .{});
    const inserted = try conn.row(
        "INSERT INTO repository_memory (repository_id, session_id, message_id, tool_call_id, kind, body, snapshot) " ++
            "SELECT p.repository_id, s.id, ?, ?, ?, ?, ? FROM session s JOIN project p ON p.id = s.project_id " ++
            "WHERE s.id = ? AND p.repository_id IS NOT NULL RETURNING id",
        .{ message_id, call_id, @tagName(proposal.kind), text, encoded, session },
    ) orelse return error.NoRepository;
    defer inserted.deinit();
    return inserted.int(0);
}

pub fn list(conn: Conn, a: std.mem.Allocator, project: i64, limit: i64) ![]Note {
    var rows = try conn.rows(
        "SELECT n.id, n.body, n.snapshot, s.public_id, m.seq, t.seq, n.kind " ++
            "FROM repository_memory n JOIN project p ON p.repository_id = n.repository_id " ++
            "LEFT JOIN session s ON s.id = n.session_id LEFT JOIN message m ON m.id = n.message_id " ++
            "LEFT JOIN tool_call t ON t.id = n.tool_call_id WHERE p.id = ? ORDER BY n.id DESC LIMIT ?",
        .{ project, limit },
    );
    defer rows.deinit();
    var notes: std.ArrayList(Note) = .empty;
    while (rows.next()) |row| {
        try notes.append(a, .{
            .id = row.int(0),
            .kind = std.meta.stringToEnum(Kind, row.text(6)) orelse return error.InvalidMemoryKind,
            .body = try a.dupe(u8, row.text(1)),
            .snapshot = try std.json.parseFromSliceLeaky(Snapshot, a, row.text(2), .{ .allocate = .alloc_always }),
            .session = if (row.nullableText(3)) |id| try a.dupe(u8, id) else null,
            .message = row.nullableInt(4),
            .call = row.nullableInt(5),
        });
    }
    return notes.toOwnedSlice(a);
}

pub fn forget(conn: Conn, project: i64, id: i64) !bool {
    const row = try conn.row("DELETE FROM repository_memory WHERE id = ? AND repository_id = (SELECT repository_id FROM project WHERE id = ?) RETURNING id", .{ id, project }) orelse return false;
    defer row.deinit();
    return true;
}

pub fn edit(conn: Conn, a: std.mem.Allocator, session: i64, id: i64, text: []const u8) !bool {
    const row = try conn.row(
        "UPDATE repository_memory SET body = ?, kind = 'manual', session_id = ?, message_id = NULL, tool_call_id = NULL " ++
            "WHERE id = ? AND repository_id = (SELECT p.repository_id FROM session s JOIN project p ON p.id = s.project_id WHERE s.id = ?) RETURNING id",
        .{ try clean(a, text), session, id, session },
    ) orelse return false;
    defer row.deinit();
    return true;
}

pub fn clean(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_text or !std.unicode.utf8ValidateSlice(trimmed)) return error.InvalidMemoryText;
    if (!try safeText(a, trimmed)) return error.MemoryContainsSecret;
    return trimmed;
}

pub fn safeText(a: std.mem.Allocator, text: []const u8) !bool {
    const scrubbed = try redact.scrub(a, text);
    defer a.free(scrubbed);
    return eql(text, scrubbed);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
