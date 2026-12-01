const std = @import("std");

const pkg = @import("build.zig.zon");

/// What `zig build release` produces, one directory each.
const targets: []const std.Target.Query = &.{
    .{ .cpu_arch = .aarch64, .os_tag = .macos },
    // NOTE: Zig 0.17.0 and 0.17.1 use an undersized termios buffer with glibc, crashing TUI startup: https://codeberg.org/ziglang/zig/issues/37228
    // .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // What the program calls itself, from `build.zig.zon`: binary name, XDG dirs, prints.
    const options = b.addOptions();
    options.addOption([]const u8, "name", @tagName(pkg.name));
    options.addOption([]const u8, "version", b.option([]const u8, "version", "The compiled binary version, if overriding the build.zig.zon version") orelse pkg.version);

    const exe = binary(b, target, optimize, options);
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // Run mcp's own tests here so one command covers the whole tree.
    const mcp = b.dependency("mcp", .{ .target = target, .optimize = optimize });
    const mcp_tests = b.addTest(.{
        .root_module = mcp.module("mcp"),
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    const run_mcp_tests = b.addRunArtifact(mcp_tests);

    const mcp_test_step = b.step("test-mcp", "Run the mcp package's tests on their own");
    mcp_test_step.dependOn(&run_mcp_tests.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mcp_tests.step);
    test_step.dependOn(&run_exe_tests.step);

    const fixtures = b.addExecutable(.{
        .name = "acp-fixtures",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/acp_fixtures.zig"),
            .target = b.graph.host,
            .imports = &.{.{ .name = "mcp", .module = b.dependency("mcp", .{
                .target = b.graph.host,
                .optimize = .debug,
            }).module("mcp") }},
        }),
    });
    b.step("acp-fixtures", "Print desktop ACP fixtures").dependOn(&b.addRunArtifact(fixtures).step);

    const release_step = b.step("release", "Build every target into zig-out/<triple>");
    for (targets) |query| {
        const cross = binary(b, b.resolveTargetQuery(query), .safe, options);
        const installed = b.addInstallArtifact(cross, .{
            .dest_dir = .{ .override = .{ .custom = try query.zigTriple(b.allocator) } },
        });
        release_step.dependOn(&installed.step);
    }

    const archive = @tagName(pkg.name) ++ ".tar.gz";
    const tar_step = b.step("tar", "Package what `release` built into " ++ archive);

    const tar_cmd = b.addSystemCommand(&.{ "tar", "-czf", archive, "-C" });
    tar_cmd.setCwd(b.path(""));
    tar_cmd.addDirectoryArg2(b.graph.path(.install_prefix, ""), .{ .make_absolute = true });
    for (targets) |query| {
        tar_cmd.addArg(try query.zigTriple(b.allocator));
    }

    tar_cmd.has_side_effects = true;
    tar_cmd.step.dependOn(release_step);
    tar_step.dependOn(&tar_cmd.step);
}

/// One executable for one target. Its dependencies are resolved here rather
/// than once for the whole build: a C dependency compiled for the host and
/// linked into a binary for somewhere else fails at the linker, naming symbols
/// (`open64`, `mmap64`) that say nothing about the real mistake.
fn binary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    options: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const unicode = b.dependency("uucode", .{
        .target = target,
        .optimize = optimize,
        .fields = @as([]const []const u8, &.{ "east_asian_width", "grapheme_break", "general_category", "is_emoji_presentation", "case_folding_full" }),
    }).module("uucode");
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize, .external_uucode = true });
    vaxis.module("vaxis").addImport("uucode", unicode);
    const ollama = b.dependency("ollama", .{ .target = target, .optimize = optimize });
    const zqlite = b.dependency("zqlite", .{ .target = target, .optimize = optimize });
    const clap = b.dependency("clap", .{ .target = target, .optimize = optimize });
    const mcp = b.dependency("mcp", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = @tagName(pkg.name),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis.module("vaxis") },
                .{ .name = "uucode", .module = unicode },
                .{ .name = "ollama", .module = ollama.module("ollama") },
                .{ .name = "zqlite", .module = zqlite.module("zqlite") },
                .{ .name = "clap", .module = clap.module("clap") },
                .{ .name = "mcp", .module = mcp.module("mcp") },
            },
        }),
    });

    exe.root_module.addOptions("pkg", options);
    return exe;
}
