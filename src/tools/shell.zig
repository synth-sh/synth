//! Running commands.

const std = @import("std");
const builtin = @import("builtin");
const ansi = @import("../core/ansi.zig");
const redact = @import("../core/redact.zig");

const tool = @import("tool.zig");
const Context = tool.Context;
const Input = tool.Input;
const Output = tool.Output;

/// Cap on captured output, so a runaway command cannot flood the context.
pub const output_limit: std.Io.Limit = .limited(64 * 1024);

/// How long one wait for output lasts before the loop looks up to see whether
/// it has been cancelled or run out of time.
///
/// A command that produces nothing - the common shape of a hung one - would
/// otherwise leave this blocked in `fill` with nothing checking anything, which
/// is what made cancelling a turn wait for the command rather than end it.
const poll_slice_ms: u64 = 100;
pub const tool_name = "bash";

pub const all: []const tool.Tool = &.{
    .{
        .name = tool_name,
        .description = "Run a shell command from the session working directory and return its output. Use cd within a command to run it from another directory.",
        .schema =
        \\{"type":"object","properties":{"command":{"type":"string"}},"required":["command"]}
        ,
        .handler = bash,
    },
};

fn bash(ctx: Context, input: Input) !Output {
    const command = input.string("command") orelse
        return Output.err(try ctx.allocator.dupe(u8, "bash: 'command' is required"));

    if (ctx.terminal) |through| {
        const ran = through.run(through.context, ctx, command) catch |err| return failed(ctx, err);
        if (ran) |done| {
            defer ctx.allocator.free(done.output);
            return report(ctx, done.output, "", done.exit_code orelse 1, done.truncated);
        }
    }

    var dir = std.Io.Dir.cwd().openDir(ctx.io, ctx.project_root, .{}) catch |err| {
        return Output.err(try std.fmt.allocPrint(
            ctx.allocator,
            "bash: cannot open working directory: {s}",
            .{@errorName(err)},
        ));
    };
    defer dir.close(ctx.io);

    const result = run(ctx, dir, command) catch |err| return failed(ctx, err);
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);

    const code: u32 = switch (result.term) {
        .exited => |c| c,
        else => 1,
    };
    return report(ctx, result.stdout, result.stderr, code, false);
}

fn failed(ctx: Context, err: anyerror) !Output {
    return switch (err) {
        error.Timeout => Output.err(try ctx.allocator.dupe(
            u8,
            "bash: timed out and was killed, along with anything it started. " ++
                "Long-running work belongs in the background, or split into steps that finish.",
        )),
        error.Canceled => Output.err(try ctx.allocator.dupe(
            u8,
            "bash: cancelled, and the command was killed",
        )),
        else => Output.err(try std.fmt.allocPrint(
            ctx.allocator,
            "bash: {s}",
            .{@errorName(err)},
        )),
    };
}

fn report(ctx: Context, stdout: []const u8, stderr: []const u8, code: u32, truncated: bool) !Output {
    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();

    if (truncated) try out.writer.writeAll("(the start of the output was cut)\n");
    if (stdout.len > 0) try out.writer.writeAll(stdout);
    if (stderr.len > 0) {
        if (stdout.len > 0) try out.writer.writeAll("\n");
        try out.writer.writeAll(stderr);
    }
    if (code != 0) {
        try out.writer.print("\n(exit code {d})", .{code});
    }
    if (out.written().len == 0) {
        try out.writer.writeAll("(no output)");
    }

    return .{ .content = try out.toOwnedSlice(), .is_error = code != 0 };
}

/// Run `command` and collect its output.
fn run(ctx: Context, dir: std.Io.Dir, command: []const u8) !Result {
    var child = try std.process.spawn(ctx.io, .{
        .argv = &.{ "bash", "-lc", command },
        .cwd = .{ .dir = dir },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = if (posix_signals) 0 else null,
    });

    var reaped = false;
    defer if (!reaped) killGroup(ctx.io, &child);

    var buffers: std.Io.File.MultiReader.Buffer(2) = undefined;
    var readers: std.Io.File.MultiReader = undefined;
    readers.init(ctx.allocator, ctx.io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer readers.deinit();

    const out_reader = readers.reader(0);
    const err_reader = readers.reader(1);
    var last_preview_ms: ?i64 = null;
    var stdout_preview: PreviewCapture = .{};
    var stderr_preview: PreviewCapture = .{};

    while (true) {
        const slice = ctx.waitSliceMs(poll_slice_ms);
        if (slice == 0) return error.Timeout;

        readers.fill(64, .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(slice)),
            .clock = .awake,
        } }) catch |err| switch (err) {
            error.EndOfStream => break,
            error.Timeout => {},
            else => |e| return e,
        };

        if (out_reader.buffered().len > output_limit.toInt().?) return error.StreamTooLong;
        if (err_reader.buffered().len > output_limit.toInt().?) return error.StreamTooLong;
        if (ctx.givenUp()) return error.Canceled;
        if (ctx.outOfTime()) return error.Timeout;

        if (ctx.preview) |reporter| {
            const now = tool.monotonicMilliseconds(ctx.io);
            if (last_preview_ms == null or now - last_preview_ms.? >= poll_slice_ms) {
                last_preview_ms = now;
                stdout_preview.publish(ctx.allocator, reporter, .stdout, out_reader.buffered());
                stderr_preview.publish(ctx.allocator, reporter, .stderr, err_reader.buffered());
            }
        }
    }
    try readers.checkAnyError();

    const term = try child.wait(ctx.io);
    reaped = true;

    const stdout = try readers.toOwnedSlice(0);
    errdefer ctx.allocator.free(stdout);
    const stderr = try readers.toOwnedSlice(1);

    return .{ .stdout = stdout, .stderr = stderr, .term = term };
}

const PreviewCapture = struct {
    scanned: usize = 0,
    previous: [tool.Preview.max_bytes]u8 = undefined,
    len: usize = 0,

    fn publish(self: *PreviewCapture, allocator: std.mem.Allocator, reporter: tool.PreviewReporter, stream: tool.Preview.Stream, output: []const u8) void {
        const end = std.mem.lastIndexOfScalar(u8, output[self.scanned..], '\n') orelse {
            self.scanned = output.len;
            return;
        };
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const tail = previewTail(arena.allocator(), output[0 .. self.scanned + end + 1]) catch return;
        self.scanned = output.len;
        if (std.mem.eql(u8, tail, self.previous[0..self.len])) return;
        @memcpy(self.previous[0..tail.len], tail);
        self.len = tail.len;
        reporter.report(reporter.userdata, stream, tail);
    }
};

fn previewTail(arena: std.mem.Allocator, output: []const u8) ![]const u8 {
    const clean = if (ansi.hasControls(output)) try ansi.clean(arena, output) else output;
    const end = std.mem.lastIndexOfScalar(u8, clean, '\n') orelse return "";
    const scrubbed = try redact.scrubPreview(arena, clean[0 .. end + 1]);
    const last = std.mem.lastIndexOfScalar(u8, scrubbed, '\n') orelse return "";
    const text = validPreviewText(scrubbed[0 .. last + 1]);

    var start = text.len;
    for (0..tool.Preview.max_lines) |_| {
        const newline = std.mem.lastIndexOfScalar(u8, text[0 .. start - 1], '\n') orelse return cappedTail(text, 0);
        start = newline + 1;
    }
    return cappedTail(text, start);
}

fn cappedTail(text: []const u8, line_start: usize) []const u8 {
    var start = @max(line_start, text.len -| tool.Preview.max_bytes);
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

fn validPreviewText(text: []u8) []const u8 {
    var read: usize = 0;
    var written: usize = 0;
    while (read < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[read]) catch 0;
        const char = text[read..][0..@min(len, text.len - read)];
        if (len == 0 or char.len != len or !std.unicode.utf8ValidateSlice(char)) {
            text[written] = '?';
            written += 1;
            read += 1;
        } else if (len == 2 and char[0] == 0xc2 and char[1] < 0xa0) {
            text[written] = '?';
            written += 1;
            read += len;
        } else {
            std.mem.copyForwards(u8, text[written..][0..len], char);
            written += len;
            read += len;
        }
    }
    return text[0..written];
}

const Result = struct {
    stdout: []u8,
    stderr: []u8,
    term: std.process.Child.Term,
};

/// Whether the target has POSIX process groups. Windows has job objects
/// instead, which `Child.kill` does not use either, so there the direct child
/// is all that can be reached.
const posix_signals = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

/// Kill the child and everything it spawned, then reap it.
fn killGroup(io: std.Io, child: *std.process.Child) void {
    const pid = child.id orelse return;

    if (posix_signals) std.posix.kill(-pid, .TERM) catch {};
    child.kill(io);
    if (posix_signals) std.posix.kill(-pid, .KILL) catch {};
}

test "cancelling a command kills what it spawned, not just bash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const io = std.testing.io;

    var child = try std.process.spawn(io, .{
        .argv = &.{ "bash", "-lc", "( sleep 30 ) & sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pgid = child.id.?;
    errdefer killGroup(io, &child);

    var members: usize = 0;
    for (0..200) |_| {
        members = countGroup(pgid);
        if (members >= 2) break;
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expect(members >= 2);

    killGroup(io, &child);

    for (0..200) |_| {
        if (countGroup(pgid) == 0) break;
        std.Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), countGroup(pgid));
}

/// Processes currently in `pgid`, counted out of `/proc`. Test-only, and
/// deliberately forgiving: a process that exits mid-scan is simply not counted.
fn countGroup(pgid: std.posix.pid_t) usize {
    const io = std.testing.io;

    var proc = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
    defer proc.close(io);

    var found: usize = 0;
    var it = proc.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0 or !std.ascii.isDigit(entry.name[0])) continue;

        var path_buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, "/proc/{s}/stat", .{entry.name}) catch continue;

        var stat_buffer: [1024]u8 = undefined;
        const stat = readSmallFile(io, path, &stat_buffer) orelse continue;

        const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const pgrp_text = fields.next() orelse continue;

        const pgrp = std.fmt.parseInt(std.posix.pid_t, pgrp_text, 10) catch continue;
        if (pgrp == pgid) found += 1;
    }
    return found;
}

fn readSmallFile(io: std.Io, path: []const u8, buffer: []u8) ?[]const u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);

    var reader = file.reader(io, &.{});
    const n = reader.interface.readSliceShort(buffer) catch return null;
    return buffer[0..n];
}

/// A throwaway project root plus the context pointing at it, for driving
/// `bash` the way the registry would.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    reads: tool.ReadLog,
    cancelled: std.atomic.Value(bool) = .init(false),
    preview: ?tool.PreviewReporter = null,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{
            .tmp = tmp,
            .root = try std.testing.allocator.dupe(u8, buffer[0..n]),
            .reads = .init(std.testing.allocator),
        };
    }

    fn deinit(self: *Fixture) void {
        self.reads.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, command: []const u8, deadline_ms: ?i64) !Output {
        const arguments = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"command\":{f}}}",
            .{std.json.fmt(command, .{})},
        );
        defer std.testing.allocator.free(arguments);

        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, arguments, .{});
        defer parsed.deinit();

        return bash(.{
            .allocator = std.testing.allocator,
            .io = std.testing.io,
            .project_root = self.root,
            .reads = &self.reads,
            .cancelled = &self.cancelled,
            .deadline_ms = deadline_ms,
            .preview = self.preview,
        }, .{ .arguments = parsed.value });
    }
};

test "a command that finishes inside its deadline is unaffected" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var fixture = try Fixture.init();
    defer fixture.deinit();

    const out = try fixture.run("echo hello", tool.monotonicMilliseconds(std.testing.io) + 30_000);
    defer std.testing.allocator.free(out.content);

    try std.testing.expect(!out.is_error);
    try std.testing.expectEqualStrings("hello\n", out.content);
}

const PreviewObserver = struct {
    count: usize = 0,
    cancel: ?*std.atomic.Value(bool) = null,

    fn reporter(self: *PreviewObserver) tool.PreviewReporter {
        return .{ .userdata = self, .report = reportPreview };
    }

    fn reportPreview(context: *anyopaque, _: tool.Preview.Stream, _: []const u8) void {
        const self: *PreviewObserver = @ptrCast(@alignCast(context));
        self.count += 1;
        if (self.cancel) |flag| flag.store(true, .release);
    }
};

fn expectPreviewLines(capture: *const PreviewCapture, lines: []const []const u8) !void {
    const allocator = std.testing.allocator;
    const expected = try std.mem.concat(allocator, u8, lines[lines.len -| tool.Preview.max_lines..]);
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, capture.previous[0..capture.len]);
}

test "preview sanitizes accumulated reads and only publishes changed complete lines" {
    const allocator = std.testing.allocator;
    var observer: PreviewObserver = .{};
    var capture: PreviewCapture = .{};
    const base = "ready\n";
    const escape = base ++ "\x1b]0;hidden\n";
    const secret = escape ++ "title\x1b\\API_TOKEN=\"ab\n";
    const color = secret ++ "cdefghi\"\nAPI_TOKEN=ab\x1b[3";
    const utf8 = color ++ "1mcdefghi\x1b[0m\n\xc3";
    const whole = utf8 ++ "\xa9\xff\n";
    const cleaned = [_][]const u8{ base, "API_TOKEN=\"[redacted]\"\n", "API_TOKEN=[redacted]\n", "é?\n" };

    capture.publish(allocator, observer.reporter(), .stdout, base);
    capture.publish(allocator, observer.reporter(), .stdout, escape);
    capture.publish(allocator, observer.reporter(), .stdout, secret);
    try std.testing.expectEqual(@as(usize, 1), observer.count);
    try expectPreviewLines(&capture, cleaned[0..1]);

    capture.publish(allocator, observer.reporter(), .stdout, color);
    try expectPreviewLines(&capture, cleaned[0..2]);
    capture.publish(allocator, observer.reporter(), .stdout, utf8);
    try expectPreviewLines(&capture, cleaned[0..3]);
    capture.publish(allocator, observer.reporter(), .stdout, whole);
    capture.publish(allocator, observer.reporter(), .stdout, whole);
    try std.testing.expectEqual(@as(usize, 4), observer.count);
    try expectPreviewLines(&capture, &cleaned);
}

test "preview holds an unfinished private key and masks it once closed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const partial = "before\n-----BEGIN PRIVATE KEY-----\nsample\n";
    try std.testing.expectEqualStrings("before\n", try previewTail(arena.allocator(), partial));
    try std.testing.expectEqualStrings("before\n[redacted]\nafter\n", try previewTail(arena.allocator(), partial ++ "-----END PRIVATE KEY-----\nafter\n"));
}

test "preview caps lines and bytes after scrubbing, at UTF-8 boundaries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const expected = @import("../core/repeat.zig").bytes("line\n", tool.Preview.max_lines - 1) ++ "newest\n";
    try std.testing.expectEqualStrings(expected, try previewTail(arena.allocator(), "oldest\n" ++ expected));
    const tail = try previewTail(arena.allocator(), @import("../core/repeat.zig").bytes("é", tool.Preview.max_bytes) ++ "\n");
    try std.testing.expectEqual(@as(usize, tool.Preview.max_bytes - 1), tail.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(tail));
    const scrubbed = try previewTail(arena.allocator(), "API_TOKEN=" ++ &@as([2 * tool.Preview.max_bytes]u8, @splat('a')) ++ "\n");
    try std.testing.expectEqualStrings("API_TOKEN=[redacted]\n", scrubbed);
}

test "a command that outlives its deadline is killed rather than waited on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var fixture = try Fixture.init();
    defer fixture.deinit();

    var observer: PreviewObserver = .{};
    fixture.preview = observer.reporter();
    const started = tool.monotonicMilliseconds(std.testing.io);
    const out = try fixture.run("printf 'started\\n'; sleep 30", started + 1_000);
    defer std.testing.allocator.free(out.content);

    try std.testing.expect(out.is_error);
    try std.testing.expectEqual(@as(usize, 1), observer.count);
    try std.testing.expect(std.mem.indexOf(u8, out.content, "timed out") != null);
    try std.testing.expect(tool.monotonicMilliseconds(std.testing.io) - started < 10_000);
}

test "a cancelled command stops without waiting for its output" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var fixture = try Fixture.init();
    defer fixture.deinit();

    var observer: PreviewObserver = .{ .cancel = &fixture.cancelled };
    fixture.preview = observer.reporter();

    const started = tool.monotonicMilliseconds(std.testing.io);
    const out = try fixture.run("printf 'started\\n'; sleep 30", started + 5_000);
    defer std.testing.allocator.free(out.content);

    try std.testing.expect(out.is_error);
    try std.testing.expectEqual(@as(usize, 1), observer.count);
    try std.testing.expect(std.mem.indexOf(u8, out.content, "cancelled") != null);
    try std.testing.expect(tool.monotonicMilliseconds(std.testing.io) - started < 10_000);
}

test "live previews do not change the captured output limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var fixture = try Fixture.init();
    defer fixture.deinit();
    var observer: PreviewObserver = .{};
    fixture.preview = observer.reporter();
    const started = tool.monotonicMilliseconds(std.testing.io);
    const out = try fixture.run("printf '%65537s' x", started + 5_000);
    defer std.testing.allocator.free(out.content);

    try std.testing.expect(out.is_error);
    try std.testing.expectEqualStrings("bash: StreamTooLong", out.content);
    try std.testing.expectEqual(@as(usize, 0), observer.count);
}

test "a deadline already past stops before anything is waited for" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var fixture = try Fixture.init();
    defer fixture.deinit();

    const out = try fixture.run("sleep 30", tool.monotonicMilliseconds(std.testing.io) - 1);
    defer std.testing.allocator.free(out.content);

    try std.testing.expect(out.is_error);
    try std.testing.expect(std.mem.indexOf(u8, out.content, "timed out") != null);
}
