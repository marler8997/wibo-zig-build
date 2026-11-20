//! Uses wibo as another project's build does: a dependency that runs a Windows program while
//! building. The program (compile.zig) compiles HLSL with Microsoft's d3dcompiler_47.dll, and has
//! to give the bytes it gives on Windows, where this runs it without wibo.

pub fn build(b: *std.Build) void {
    const host = b.graph.host.result;
    // wibo's target: by default the one for this machine
    const wibo_target = b.standardTargetOptions(.{ .default_target = switch (host.os.tag) {
        .macos => .{ .cpu_arch = .x86_64, .os_tag = .macos },
        else => .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl },
    } });
    const wibo: ?std.Build.LazyPath = if (host.os.tag == .windows) null else b.dependency("wibo", .{
        .target = wibo_target,
        .optimize = .ReleaseFast,
        // d3dcompiler_47.dll has its C runtime linked in
        .@"wine-dlls" = false,
    }).namedLazyPath("wibo");

    const msvcup = b.addRunArtifact(b.dependency("msvcup", .{ .target = b.graph.host, .optimize = .ReleaseSafe }).artifact("msvcup"));
    msvcup.addArgs(&.{ "install", "--channel", "vs18-stable", "--manifest-update-off", "--lock-file" });
    msvcup.addFileArg(b.path("fxc.lock"));
    msvcup.addArg("--add-recipes");
    msvcup.addFileArg(b.path("fxc.recipes"));
    msvcup.addArg("--no-builtin-recipes");
    const fxc = msvcup.addOutputDirectoryArg("fxc");
    msvcup.addArg("fxc-10.0.28000.6");
    const dll = fxc.path(b, "Windows Kits/10/bin/10.0.28000.0/x86/d3dcompiler_47.dll");

    const compile = b.addExecutable(.{
        .name = "compile",
        .root_module = b.createModule(.{
            .root_source_file = b.path("compile.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows }),
            .optimize = .ReleaseSmall,
            .single_threaded = true,
        }),
    });
    compile.subsystem = .console;
    compile.entry = .{ .symbol_name = "wWinMainCRTStartup" };

    const test_step = b.step("test", "Compile shaders with d3dcompiler_47.dll, under wibo unless this is Windows");
    b.default_step = test_step;

    // a shader (and the file it includes), to the bytes the DLL gives on Windows
    {
        const run = runCompile(b, wibo, compile, dll, "shader.hlsl");
        const cso = run.addOutputFileArg("shader.cso");
        run.addFileInput(b.path("shader.hlsli"));
        const check = b.addRunArtifact(b.addExecutable(.{
            .name = "check_sha256",
            .root_module = b.createModule(.{ .root_source_file = b.path("check_sha256.zig"), .target = b.graph.host }),
        }));
        check.addFileArg(cso);
        check.addArg("5f4ddd752e5faf8ea3d146ebf835969d553b46e1b3b9d50ac21a9843a750f06b");
        check.expectExitCode(0);
        test_step.dependOn(&check.step);
    }
    // a shader with an error: the compiler's message, and the program's exit code, come through
    {
        const run = runCompile(b, wibo, compile, dll, "error.hlsl");
        _ = run.addOutputFileArg("error.cso");
        run.expectStdErrMatch("error X3004: undeclared identifier 'undeclared'");
        run.expectExitCode(1);
        test_step.dependOn(&run.step);
    }
}

fn runCompile(b: *std.Build, wibo: ?std.Build.LazyPath, compile: *std.Build.Step.Compile, dll: std.Build.LazyPath, source: []const u8) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, b.fmt("compile {s}", .{source}));
    if (wibo) |w| run.addFileArg(w);
    run.addArtifactArg(compile);
    run.addFileArg(dll);
    run.addFileArg(b.path(source));
    return run;
}

const std = @import("std");
