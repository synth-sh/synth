//! Working out what project we are in.

const std = @import("std");

const pkg = @import("pkg");

const Project = @This();

/// How far up the tree to look for a repository root before giving up.
const max_walk_up = 64;

pub const Vcs = enum { none, git };

/// Absolute checkout root, or the working directory outside Git. Owned.
root: []const u8,
/// Directory the harness was launched from. Owned.
cwd: []const u8,
vcs: Vcs = .none,
/// Canonical Git common directory, shared by linked worktrees. Owned.
git_common_dir: ?[]const u8 = null,
/// Current branch, when it can be read cheaply. Owned.
branch: ?[]const u8 = null,

pub fn deinit(self: *Project, allocator: std.mem.Allocator) void {
    allocator.free(self.root);
    allocator.free(self.cwd);
    if (self.git_common_dir) |dir| allocator.free(dir);
    if (self.branch) |branch| allocator.free(branch);
}

pub fn repositoryPath(self: *const Project) ?[]const u8 {
    return switch (self.vcs) {
        .none => self.root,
        .git => self.git_common_dir,
    };
}

/// Display name for the project: the last path component of its root.
pub fn name(self: *const Project) []const u8 {
    if (self.root.len == 0) return pkg.name;
    return std.fs.path.basename(self.root);
}

/// `cwd` relative to the project root, or "" when they are the same. Borrowed
/// from `cwd`.
pub fn relativeCwd(self: *const Project) []const u8 {
    if (self.cwd.len <= self.root.len) return "";
    if (!std.mem.startsWith(u8, self.cwd, self.root)) return "";
    return std.mem.trimStart(u8, self.cwd[self.root.len..], "/");
}

/// Walk up from `cwd` looking for a `.git` entry. Matches a file as well as a
/// directory, because a linked worktree's `.git` is a file pointing elsewhere.
pub fn detect(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8) !Project {
    var dir = cwd;
    var steps: usize = 0;
    while (steps < max_walk_up) : (steps += 1) {
        if (dir.len == 0) break;

        const git_path = try std.fs.path.join(allocator, &.{ dir, ".git" });
        defer allocator.free(git_path);

        if (std.Io.Dir.cwd().statFile(io, git_path, .{ .follow_symlinks = false })) |git_stat| {
            var project = try withPaths(allocator, dir, cwd);
            errdefer project.deinit(allocator);
            try project.inspectGit(allocator, io, git_path, git_stat.kind);
            return project;
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        }

        const parent = std.fs.path.dirname(dir) orelse break;
        if (parent.len == dir.len) break;
        dir = parent;
    }

    return withPaths(allocator, cwd, cwd);
}

pub fn atCheckout(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !?Project {
    const dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    defer dir.close(io);

    var project = try withPaths(allocator, root, root);
    errdefer project.deinit(allocator);
    const git_path = try std.fs.path.join(allocator, &.{ root, ".git" });
    defer allocator.free(git_path);
    const git_stat = dir.statFile(io, ".git", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return project,
        error.Canceled => return error.Canceled,
        else => {
            project.deinit(allocator);
            return null;
        },
    };
    try project.inspectGit(allocator, io, git_path, git_stat.kind);
    return project;
}

fn withPaths(allocator: std.mem.Allocator, root: []const u8, cwd: []const u8) !Project {
    const owned_root = try allocator.dupe(u8, root);
    errdefer allocator.free(owned_root);
    return .{ .root = owned_root, .cwd = try allocator.dupe(u8, cwd) };
}

fn inspectGit(self: *Project, allocator: std.mem.Allocator, io: std.Io, git_path: []const u8, kind: std.Io.File.Kind) !void {
    self.vcs = .git;
    self.readGit(allocator, io, git_path, kind) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => {},
    };
}

fn readGit(self: *Project, allocator: std.mem.Allocator, io: std.Io, git_path: []const u8, entry_kind: std.Io.File.Kind) !void {
    const fs = std.Io.Dir.cwd();
    const kind = if (entry_kind == .sym_link) (try fs.statFile(io, git_path, .{})).kind else entry_kind;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const git_dir = switch (kind) {
        .directory => try allocator.dupe(u8, git_path),
        .file => blk: {
            const pointer = try readMetadata(fs, io, git_path, &buffer);
            const prefix = "gitdir:";
            if (!std.mem.startsWith(u8, pointer, prefix)) return error.InvalidGitMetadata;
            break :blk try metadataPath(allocator, self.root, std.mem.trim(u8, pointer[prefix.len..], " \t\r\n"));
        },
        else => return error.InvalidGitMetadata,
    };
    defer allocator.free(git_dir);

    const dir = try fs.openDir(io, git_dir, .{});
    defer dir.close(io);
    const head = try readMetadata(dir, io, "HEAD", &buffer);
    const symbolic = "ref: refs/";
    const heads = "ref: refs/heads/";
    if (std.mem.startsWith(u8, head, symbolic) and head.len > symbolic.len) {
        if (std.mem.startsWith(u8, head, heads) and head.len > heads.len) {
            self.branch = try allocator.dupe(u8, head[heads.len..]);
        }
    } else {
        if (head.len != 40 and head.len != 64) return error.InvalidGitMetadata;
        for (head) |c| {
            if (!std.ascii.isHex(c)) return error.InvalidGitMetadata;
        }
    }

    if (readMetadata(dir, io, "commondir", &buffer)) |common| {
        const common_dir = try metadataPath(allocator, git_dir, common);
        defer allocator.free(common_dir);
        const common_handle = try fs.openDir(io, common_dir, .{});
        defer common_handle.close(io);
        const len = try common_handle.realPath(io, &buffer);
        self.git_common_dir = try allocator.dupe(u8, buffer[0..len]);
    } else |err| switch (err) {
        error.FileNotFound => {
            const len = try dir.realPath(io, &buffer);
            self.git_common_dir = try allocator.dupe(u8, buffer[0..len]);
        },
        else => return err,
    }
}

fn readMetadata(dir: std.Io.Dir, io: std.Io, path: []const u8, buffer: []u8) ![]const u8 {
    if ((try dir.statFile(io, path, .{})).kind != .file) return error.InvalidGitMetadata;
    const bytes = try dir.readFile(io, path, buffer);
    const line = std.mem.trimEnd(u8, bytes, "\r\n");
    if (bytes.len == buffer.len or line.len == 0 or std.mem.indexOfAny(u8, line, "\x00\r\n") != null) return error.InvalidGitMetadata;
    return line;
}

fn metadataPath(allocator: std.mem.Allocator, base: []const u8, path: []const u8) ![]const u8 {
    if (path.len == 0) return error.InvalidGitMetadata;
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);
    return std.fs.path.join(allocator, &.{ base, path });
}

test "linked worktrees share a common directory but not a branch or root" {
    const testing = std.testing;
    const io = testing.io;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;

    try dir.createDirPath(io, "repo/.git/worktrees/linked");
    try dir.createDirPath(io, "linked/src");
    try dir.createDirPath(io, "clone/.git");
    try dir.createDirPath(io, "plain");
    try dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try dir.writeFile(io, .{ .sub_path = "linked/.git", .data = "gitdir: ../repo/.git/worktrees/linked\n" });
    try dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/linked/commondir", .data = "../..\n" });
    try dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/linked/HEAD", .data = "ref: refs/heads/topic\n" });
    try dir.writeFile(io, .{ .sub_path = "clone/.git/HEAD", .data = "ref: refs/heads/main\n" });

    const main = try detect(a, io, try dir.realPathFileAlloc(io, "repo", a));
    const linked_root = try dir.realPathFileAlloc(io, "linked", a);
    const linked = try detect(a, io, try dir.realPathFileAlloc(io, "linked/src", a));
    const clone = try detect(a, io, try dir.realPathFileAlloc(io, "clone", a));
    const plain = (try atCheckout(a, io, try dir.realPathFileAlloc(io, "plain", a))).?;
    try testing.expectEqualStrings(main.repositoryPath().?, linked.repositoryPath().?);
    try testing.expect(!std.mem.eql(u8, main.repositoryPath().?, clone.repositoryPath().?));
    try testing.expectEqualStrings(plain.root, plain.repositoryPath().?);
    try testing.expectEqualStrings("main", main.branch.?);
    try testing.expectEqualStrings("topic", linked.branch.?);
    try testing.expectEqualStrings(linked_root, linked.root);

    try dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/linked/HEAD", .data = "0123456789012345678901234567890123456789\n" });
    const detached = (try atCheckout(a, io, linked_root)).?;
    try testing.expectEqualStrings(main.repositoryPath().?, detached.repositoryPath().?);
    try testing.expectEqual(@as(?[]const u8, null), detached.branch);
}

test "relativeCwd" {
    var project: Project = .{
        .root = try std.testing.allocator.dupe(u8, "/repo"),
        .cwd = try std.testing.allocator.dupe(u8, "/repo/src/tui"),
    };
    defer project.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("src/tui", project.relativeCwd());
    try std.testing.expectEqualStrings("repo", project.name());
}
