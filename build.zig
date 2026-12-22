pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_arch = .x86, .os_tag = .linux, .abi = .musl } });
    const optimize = b.standardOptimizeOption(.{});
    const t = target.result;
    const macos = switch (t.os.tag) {
        .linux => false,
        .macos => true,
        else => std.process.fatal("wibo-zig-build: wibo runs on Linux and macOS, not {t}", .{t.os.tag}),
    };
    const arch: []const u8 = switch (t.cpu.arch) {
        .x86 => if (macos) std.process.fatal("wibo-zig-build: wibo runs on x86_64 macOS, not x86", .{}) else "x86",
        .x86_64 => "x86_64",
        else => std.process.fatal("wibo-zig-build: wibo runs on x86 and x86_64, not {t}", .{t.cpu.arch}),
    };

    const wibo_src = b.dependency("patch", .{
        .source = b.dependency("upstream", .{}).path(""),
        .patches = &[_]std.Build.LazyPath{
            // d3dcompiler_47.dll needs it, for a shader's #include (https://github.com/decompals/wibo/pull/158 adds it)
            b.path("patches/getfilesizeex.patch"),
            // works around a bug in zig's Mach-O linker, explained in the patch
            b.path("patches/macos-weak-symbols.patch"),
            // programs that use zig's std need it, to write to stderr (https://github.com/decompals/wibo/pull/178 adds it)
            b.path("patches/peb-std-handles.patch"),
        },
    }).namedLazyPath("patched");
    const mimalloc = b.dependency("mimalloc", .{});

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });

    mod.addCSourceFiles(.{
        .root = mimalloc.path(""),
        .files = &.{"src/static.c"},
        .flags = &.{
            "-fvisibility=hidden",
            "-ftls-model=local-dynamic",
            "-fno-builtin-malloc",
            "-Wno-psabi",
            "-Wno-builtin-macro-redefined",
            "-D__DATE__=\"-\"",
            "-D__TIME__=\"-\"",
            "-Wno-atomic-alignment",
        },
    });
    mod.addIncludePath(mimalloc.path("include"));
    mod.addCMacro("MI_MALLOC_OVERRIDE", "1");
    if (macos) {
        mod.addCMacro("MI_OSX_ZONE", "1");
        mod.addCMacro("MI_OSX_INTERPOSE", "1");
    } else mod.addCMacro("MI_USE_BUILTIN_THREAD_POINTER", "1");
    if (t.abi.isMusl()) mod.addCMacro("MI_LIBC_MUSL", "1");
    if (t.ptrBitWidth() == 64) mod.addCMacro("MI_DEBUG", "0");

    const wibo_flags: []const []const u8 = &.{ "-std=c++20", "-fno-exceptions", "-fno-rtti", "-fno-sanitize=alignment,enum" };
    mod.addCSourceFiles(.{ .root = wibo_src, .files = &wibo_sources, .flags = wibo_flags });
    if (macos) {
        // headers wibo includes that zig's macOS headers don't have
        mod.addIncludePath(b.path("include/darwin"));
        mod.addCSourceFiles(.{ .root = wibo_src, .files = &.{ "src/async_io_kqueue.cpp", "src/processes_darwin.cpp" }, .flags = wibo_flags });
        mod.addCSourceFile(.{ .file = wibo_src.path(b, "src/setup_darwin.cpp"), .flags = std.mem.concat(b.allocator, []const u8, &.{ wibo_flags, &.{"-fms-extensions"} }) catch @panic("OOM") });
    } else {
        mod.addCSourceFiles(.{ .root = wibo_src, .files = &.{ "src/async_io_epoll.cpp", "src/processes_linux.cpp", "src/setup_linux.cpp" }, .flags = wibo_flags });
    }
    mod.addCSourceFiles(.{ .root = wibo_src, .files = &.{"dll/advapi32/md5.c"} });
    mod.addAssemblyFile(wibo_src.path(b, "src/setup.S"));

    const gen_exe = b.addExecutable(.{
        .name = "trampolines",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/trampolines.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
        }),
    });
    const trampoline_headers = b.addWriteFiles();
    const trampolines_step = b.step("trampolines", "Install the generated trampolines to zig-out/trampolines");
    for (trampoline_modules) |m| {
        const out = trampolines(b, gen_exe, wibo_src, t, m.name, m.headers);
        mod.addAssemblyFile(out.asm_file);
        _ = trampoline_headers.addCopyFile(out.header, b.fmt("{s}_trampolines.h", .{m.name}));
        trampolines_step.dependOn(&b.addInstallFile(out.asm_file, b.fmt("trampolines/{s}/{s}_trampolines.S", .{ arch, m.name })).step);
        trampolines_step.dependOn(&b.addInstallFile(out.header, b.fmt("trampolines/{s}/{s}_trampolines.h", .{ arch, m.name })).step);
    }
    for ([_][]const u8{ "_GNU_SOURCE", "_FILE_OFFSET_BITS", "_TIME_BITS" }, [_][]const u8{ "1", "64", "64" }) |name, value| mod.addCMacro(name, value);
    mod.addCMacro("WIBO_ENABLE_LIBURING", "0");
    const embed_wine_dlls = b.option(bool, "wine-dlls", "Embed Wine's C runtime DLLs (msvcrt, ucrtbase, ...), for programs that load them (default: true)") orelse true;
    if (embed_wine_dlls) {
        const dlls = b.addWriteFiles();
        for (wine_dlls) |d| {
            const fetch = b.lazyDependency("fetch", .{
                .url = b.fmt("https://github.com/encounter/winedll/releases/download/" ++ wine_dll_release ++ "/{s}.dll", .{d.name}),
                .sha256 = d.sha256,
            }) orelse continue;
            _ = dlls.addCopyFile(fetch.namedLazyPath("file"), b.fmt("{s}.dll", .{d.name}));
            mod.addCSourceFile(.{
                .file = wibo_src.path(b, b.fmt("dll/{s}.cpp", .{d.name})),
                .flags = &.{ "-std=c++20", "-fno-exceptions", "-fno-rtti", "-fno-sanitize=alignment,enum", b.fmt("-DEMBED_PATH=\"{s}.dll\"", .{d.name}) },
            });
        }
        mod.addIncludePath(dlls.getDirectory());
    }
    for (wine_dlls) |d| mod.addCMacro(d.flag, if (embed_wine_dlls) "1" else "0");
    mod.addIncludePath(wibo_src.path(b, "dll"));
    mod.addIncludePath(wibo_src.path(b, "src"));
    mod.addIncludePath(trampoline_headers.getDirectory());
    mod.addIncludePath(b.addWriteFiles().add("version_info.h", b.fmt(
        \\#pragma once
        \\namespace wibo {{
        \\constexpr const char kVersionString[] = "1.3.0 ({s} {s})";
        \\}}
        \\
    , .{ if (macos) "Darwin" else "Linux", if (t.cpu.arch == .x86) "i686" else "x86_64" })).dirname());

    // macOS can't link statically, and its layout (see tools/macho_layout.zig) is finished after
    // zig links it
    const exe = b.addExecutable(.{ .name = "wibo", .root_module = mod, .linkage = if (macos) null else .static });
    exe.pie = false;
    const wibo: std.Build.LazyPath = if (macos) blk: {
        exe.pagezero_size = 0x7E001000;
        const layout = b.addRunArtifact(b.addExecutable(.{
            .name = "macho_layout",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/macho_layout.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
            }),
        }));
        layout.addArtifactArg(exe);
        const out = layout.addOutputFileArg("wibo");
        b.getInstallStep().dependOn(&b.addInstallBinFile(out, "wibo").step);
        break :blk out;
    } else blk: {
        exe.image_base = 0x70000000;
        b.installArtifact(exe);
        break :blk exe.getEmittedBin();
    };
    // for dependents: the finished wibo, on Linux and macOS alike (there's no macOS artifact)
    b.addNamedLazyPath("wibo", wibo);
    // where it can run: a macOS wibo only on macOS (Rosetta on Apple silicon), a Linux one
    // wherever zig's foreign checks say
    const runs_here = !macos or b.graph.host.result.os.tag == .macos;

    const run = runWibo(b, exe, wibo, macos);
    run.addPassthruArgs();
    b.step("run", "Run wibo (zig build run -- PROGRAM.exe ARGS...)").dependOn(&run.step);

    const test_step = b.step("test", "Run wibo's fixture tests under wibo (built everywhere, run where wibo runs)");
    const fixture_target = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows, .abi = .gnu });
    const fixtures = b.addWriteFiles();
    for (fixture_dlls) |d| {
        const lib = b.addLibrary(.{ .name = d.name, .linkage = .dynamic, .root_module = fixtureModule(b, wibo_src, fixture_target, d.source) });
        _ = fixtures.addCopyFile(lib.getEmittedBin(), b.fmt("{s}.dll", .{d.name}));
    }
    for (fixture_bins) |f| {
        const m = fixtureModule(b, wibo_src, fixture_target, b.fmt("test/{s}.c", .{f.name}));
        for (f.libs) |lib| m.linkSystemLibrary(lib, .{});
        if (f.rc) |rc| m.addWin32ResourceFile(.{ .file = wibo_src.path(b, rc) });
        const fixture = b.addExecutable(.{ .name = f.name, .root_module = m });
        _ = fixtures.addCopyFile(fixture.getEmittedBin(), b.fmt("{s}.exe", .{f.name}));
    }
    if (!runs_here) {
        // built, not run
        test_step.dependOn(&fixtures.step);
        test_step.dependOn(b.getInstallStep());
        return;
    }
    for (fixture_bins) |f| {
        const test_run = runWibo(b, exe, wibo, macos);
        // a Linux wibo where Linux programs don't run: skipped
        if (!macos) test_run.skip_foreign_checks = true;
        test_run.setName(f.name);
        for (f.env) |e| test_run.setEnvironmentVariable(e[0], e[1]);
        test_run.addFileArg(fixtures.getDirectory().path(b, b.fmt("{s}.exe", .{f.name})));
        test_run.setCwd(fixtures.getDirectory());
        test_run.expectExitCode(0);
        test_step.dependOn(&test_run.step);
    }
}

/// A run of wibo: the artifact on Linux (so zig's foreign checks apply), the finished file on
/// macOS.
fn runWibo(b: *std.Build, exe: *std.Build.Step.Compile, wibo: std.Build.LazyPath, macos: bool) *std.Build.Step.Run {
    if (!macos) return b.addRunArtifact(exe);
    const run = std.Build.Step.Run.create(b, "run wibo");
    run.addFileArg(wibo);
    return run;
}

fn fixtureModule(b: *std.Build, wibo_src: std.Build.LazyPath, target: std.Build.ResolvedTarget, source: []const u8) *std.Build.Module {
    const m = b.createModule(.{ .target = target, .optimize = .ReleaseFast, .link_libc = true });
    m.addCSourceFile(.{ .file = wibo_src.path(b, source), .flags = &.{ "-Wall", "-Wextra" } });
    m.addIncludePath(wibo_src.path(b, "test"));
    return m;
}

const fixture_dlls = [_]struct { name: []const u8, source: []const u8 }{
    .{ .name = "external_exports", .source = "test/external_exports.c" },
    .{ .name = "dll_attach_failure", .source = "test/dll_attach_failure.c" },
    .{ .name = "thread_notifications", .source = "test/thread_notifications.c" },
    .{ .name = "tls_reloc", .source = "test/tls_reloc_dll.c" },
};

const Fixture = struct {
    name: []const u8,
    libs: []const []const u8 = &.{},
    rc: ?[]const u8 = null,
    env: []const [2][]const u8 = &.{},
};

const fixture_bins = [_]Fixture{
    .{ .name = "test_external_dll" },          .{ .name = "test_dll_attach_failure" },
    .{ .name = "test_thread_notifications" },  .{ .name = "test_bcrypt", .libs = &.{"bcrypt"} },
    .{ .name = "test_shlwapi", .libs = &.{"shlwapi"} }, .{ .name = "test_ws2", .libs = &.{"ws2_32"} },
    .{ .name = "test_resources", .libs = &.{"version"}, .rc = "test/test_resources.rc" },
    .{ .name = "test_threading" },             .{ .name = "test_temppath" },
    .{ .name = "test_gettempfilename" },       .{ .name = "test_getprocaddress" },
    .{ .name = "test_getmodulehandleex" },     .{ .name = "test_tls" },
    .{ .name = "test_tls_reloc" },             .{ .name = "test_fls" },
    .{ .name = "test_handleapi" },             .{ .name = "test_findfile" },
    .{ .name = "test_getfileattributesex" },   .{ .name = "test_locale" },
    .{ .name = "test_lstrcpyn" },              .{ .name = "test_critical_section" },
    .{ .name = "test_synchapi" },              .{ .name = "test_processes" },
    .{ .name = "test_heap" },                  .{ .name = "test_actctx" },
    .{ .name = "test_overlapped_io" },         .{ .name = "test_time" },
    .{ .name = "test_ntdll_time" },            .{ .name = "test_virtualalloc" },
    .{ .name = "test_virtualquery" },          .{ .name = "test_createfilemapping" },
    .{ .name = "test_clsids", .libs = &.{"ole32"} }, .{ .name = "test_rtl" },
    .{ .name = "test_rtl_bitmap" },            .{ .name = "test_ntquery" },
    .{ .name = "test_ntqueryfile" },           .{ .name = "test_ntreadfile" },
    .{ .name = "test_ntwritefile" },           .{ .name = "test_pipe_io" },
    .{ .name = "test_namedpipe" },             .{ .name = "test_sysdir" },
    .{ .name = "test_stringapiset" },          .{ .name = "test_srw_lock" },
    .{ .name = "test_init_once" },             .{ .name = "test_wait_on_address", .libs = &.{"api-ms-win-core-synch-l1-2-0"} },
    .{ .name = "test_env_strings" },           .{ .name = "test_oleaut32", .libs = &.{"oleaut32"} },
    .{ .name = "test_charupperbuff", .libs = &.{"user32"} }, .{ .name = "test_charlowerbuff", .libs = &.{"user32"} },
    .{ .name = "test_outputdebugstring" },     .{ .name = "test_fullpath" },
    .{ .name = "test_fpu_state" },             .{ .name = "test_movefileex" },
    .{ .name = "test_heapvalidate" },          .{ .name = "test_init_once_execute" },
    .{ .name = "test_gettickcount64" },        .{ .name = "test_sethandlecount" },
    .{ .name = "test_peb_std_handles" },
    .{ .name = "test_slist_interlocked" },     .{ .name = "test_locale_ex" },
    .{ .name = "test_sync_ex" },
    .{ .name = "test_fixed_clock", .libs = &.{"ntdll"}, .env = &.{ .{ "SOURCE_DATE_EPOCH", "1071482016" }, .{ "TZ", "UTC0" } } },
};

const wibo_sources = [_][]const u8{
    "dll/advapi32.cpp",                   "dll/advapi32/processthreadsapi.cpp",
    "dll/advapi32/securitybaseapi.cpp",   "dll/advapi32/winbase.cpp",
    "dll/advapi32/wincrypt.cpp",          "dll/advapi32/winreg.cpp",
    "dll/bcrypt.cpp",                     "dll/kernel32.cpp",
    "dll/kernel32/debugapi.cpp",          "dll/kernel32/errhandlingapi.cpp",
    "dll/kernel32/fibersapi.cpp",         "dll/kernel32/fileapi.cpp",
    "dll/kernel32/handleapi.cpp",         "dll/kernel32/heapapi.cpp",
    "dll/kernel32/interlockedapi.cpp",    "dll/kernel32/ioapiset.cpp",
    "dll/kernel32/libloaderapi.cpp",      "dll/kernel32/memoryapi.cpp",
    "dll/kernel32/namedpipeapi.cpp",      "dll/kernel32/processenv.cpp",
    "dll/kernel32/processthreadsapi.cpp", "dll/kernel32/profileapi.cpp",
    "dll/kernel32/stringapiset.cpp",      "dll/kernel32/synchapi.cpp",
    "dll/kernel32/sysinfoapi.cpp",        "dll/kernel32/timezoneapi.cpp",
    "dll/kernel32/winbase.cpp",           "dll/kernel32/wincon.cpp",
    "dll/kernel32/winnls.cpp",            "dll/kernel32/winnt.cpp",
    "dll/kernel32/wow64apiset.cpp",       "dll/lmgr.cpp",
    "dll/mscoree.cpp",                    "dll/ntdll.cpp",
    "dll/ole32.cpp",                      "dll/oleaut32.cpp",
    "dll/rpcrt4.cpp",
    "dll/shlwapi.cpp",                    "dll/user32.cpp",
    "dll/vcruntime.cpp",                  "dll/version.cpp",
    "dll/ws2.cpp",                        "src/access.cpp",
    "src/async_io.cpp",                   "src/errors.cpp",
    "src/files.cpp",                      "src/handles.cpp",
    "src/heap.cpp",                       "src/loader.cpp",
    "src/main.cpp",                       "src/modules.cpp",
    "src/processes_common.cpp",           "src/resources.cpp",
    "src/strutil.cpp",                    "src/tls.cpp",
};

fn trampolines(
    b: *std.Build,
    gen_exe: *std.Build.Step.Compile,
    wibo_src: std.Build.LazyPath,
    t: std.Target,
    name: []const u8,
    headers: []const []const u8,
) struct { asm_file: std.Build.LazyPath, header: std.Build.LazyPath } {
    const zig_target, const triple, const os = switch (t.cpu.arch) {
        .x86 => .{ "x86-linux-musl", "i686-linux-gnu", "linux" },
        else => if (t.os.tag == .macos)
            .{ "x86_64-macos", "x86_64-apple-darwin", "macos" }
        else
            .{ "x86_64-linux-musl", "x86_64-linux-gnu", "linux" },
    };
    var source: std.ArrayList(u8) = .empty;
    for (headers) |h| source.print(b.allocator, "#include \"{s}\"\n", .{h}) catch @panic("OOM");
    const tu = b.addWriteFiles().add(b.fmt("{s}.cpp", .{name}), source.items);

    const preprocess = std.Build.Step.Run.create(b, b.fmt("preprocess {s}", .{name}));
    preprocess.addFileArg(std.Build.LazyPath.zig_exe);
    preprocess.addArgs(&.{ "c++", "-E", "-target", zig_target, "-x", "c++", "-std=c++17", "-DWIBO_CODEGEN=1", "-Wno-gcc-install-dir-libstdcxx" });
    for ([_][]const u8{ "", "dll", "src" }) |dir| {
        preprocess.addArg("-I");
        preprocess.addDirectoryArg(wibo_src.path(b, dir));
    }
    preprocess.addFileArg(tu);
    preprocess.addArg("-o");
    const ii = preprocess.addOutputFileArg(b.fmt("{s}.ii", .{name}));

    var dumps: [3]std.Build.LazyPath = undefined;
    for (&dumps, [_][]const u8{ "-ast-dump=json", "-ast-dump", "-fdump-record-layouts-complete" }) |*dump, flag| {
        const cc1 = std.Build.Step.Run.create(b, b.fmt("clang {s} {s}", .{ flag, name }));
        cc1.addFileArg(std.Build.LazyPath.zig_exe);
        cc1.addArgs(&.{ "clang", "-cc1", "-triple", triple, "-fsyntax-only", "-x", "c++-cpp-output", "-std=c++17", flag });
        cc1.addFileArg(ii);
        dump.* = cc1.captureStdOut(.{});
    }

    const gen = b.addRunArtifact(gen_exe);
    gen.addArgs(&.{ name, if (t.cpu.arch == .x86) "x86" else "x86_64", os });
    for (dumps) |d| gen.addFileArg(d);
    const asm_file = gen.addOutputFileArg(b.fmt("{s}_trampolines.S", .{name}));
    const header = gen.addOutputFileArg(b.fmt("{s}_trampolines.h", .{name}));
    return .{ .asm_file = asm_file, .header = header };
}

const TrampolineModule = struct { name: []const u8, headers: []const []const u8 };

const trampoline_modules = [_]TrampolineModule{
    .{ .name = "advapi32", .headers = &.{ "dll/advapi32/processthreadsapi.h", "dll/advapi32/securitybaseapi.h", "dll/advapi32/winbase.h", "dll/advapi32/wincrypt.h", "dll/advapi32/winreg.h" } },
    .{ .name = "bcrypt", .headers = &.{"dll/bcrypt.h"} },
    .{ .name = "entry", .headers = &.{"src/entry.h"} },
    .{ .name = "mscoree", .headers = &.{"dll/mscoree.h"} },
    .{ .name = "version", .headers = &.{"dll/version.h"} },
    .{ .name = "rpcrt4", .headers = &.{"dll/rpcrt4.h"} },
    .{ .name = "shlwapi", .headers = &.{"dll/shlwapi.h"} },
    .{ .name = "ws2", .headers = &.{"dll/ws2.h"} },
    .{ .name = "vcruntime", .headers = &.{"dll/vcruntime.h"} },
    .{ .name = "lmgr", .headers = &.{"dll/lmgr.h"} },
    .{ .name = "ole32", .headers = &.{"dll/ole32.h"} },
    .{ .name = "oleaut32", .headers = &.{"dll/oleaut32.h"} },
    .{ .name = "user32", .headers = &.{"dll/user32.h"} },
    .{ .name = "ntdll", .headers = &.{"dll/ntdll.h"} },
    .{ .name = "kernel32", .headers = &.{
        "dll/kernel32/debugapi.h",       "dll/kernel32/errhandlingapi.h", "dll/kernel32/fibersapi.h",
        "dll/kernel32/fileapi.h",        "dll/kernel32/handleapi.h",      "dll/kernel32/heapapi.h",
        "dll/kernel32/interlockedapi.h", "dll/kernel32/ioapiset.h",       "dll/kernel32/libloaderapi.h",
        "dll/kernel32/memoryapi.h",      "dll/kernel32/namedpipeapi.h",   "dll/kernel32/processenv.h",
        "dll/kernel32/processthreadsapi.h", "dll/kernel32/profileapi.h",  "dll/kernel32/stringapiset.h",
        "dll/kernel32/synchapi.h",       "dll/kernel32/sysinfoapi.h",     "dll/kernel32/timezoneapi.h",
        "dll/kernel32/winbase.h",        "dll/kernel32/wincon.h",         "dll/kernel32/winnls.h",
        "dll/kernel32/winnt.h",          "dll/kernel32/wow64apiset.h",
    } },
};

const wine_dll_release = "2026-09-29";

const wine_dlls = [_]struct { name: []const u8, flag: []const u8, sha256: []const u8 }{
    .{ .name = "crtdll", .flag = "WIBO_HAS_CRTDLL", .sha256 = "3caf465b10ae4cb2127bc535e91a39c644b605253130d523fbf122760f422c0b" },
    .{ .name = "msvcrt", .flag = "WIBO_HAS_MSVCRT", .sha256 = "9dea2e3c73dc071430772aae0417534fd76c7be082939d9623be5432227605e3" },
    .{ .name = "msvcirt", .flag = "WIBO_HAS_MSVCIRT", .sha256 = "2086a637fb2aecb754510761f0dd04b79694e10526c4f8964e262c8cccca9db4" },
    .{ .name = "msvcrt20", .flag = "WIBO_HAS_MSVCRT20", .sha256 = "f603f5e4c20e54f2475c940199064f2f81fac5f3ae5e1b7a73bd130691a1e78c" },
    .{ .name = "msvcrt40", .flag = "WIBO_HAS_MSVCRT40", .sha256 = "d37ea23b4c36b2377817617d2a93fb53bd3bfde40a5c0ecec502b623439fe50e" },
    .{ .name = "msvcr71", .flag = "WIBO_HAS_MSVCR71", .sha256 = "3f56fd7107c45626c9e6904e6bea7e832933ea4879a743195e7fa09ab085ddac" },
    .{ .name = "msvcr90", .flag = "WIBO_HAS_MSVCR90", .sha256 = "9294a314266a6a7cd828f6d3d84b956283e1db13830b8fb27fd5429cbd966f29" },
    .{ .name = "msvcr100", .flag = "WIBO_HAS_MSVCR100", .sha256 = "624d89f0cfb67d9153582910e81d3748971959a16d3872e4503afd7708912692" },
    .{ .name = "msvcr120", .flag = "WIBO_HAS_MSVCR120", .sha256 = "f1dd6500a7aa4cf58c3c17f3d3b091f00138f7b465c363efef4bf20119a1bcaf" },
    .{ .name = "ucrtbase", .flag = "WIBO_HAS_UCRTBASE", .sha256 = "1d5e5bbf3a766e031d7d208659c097c944985cbcbc2725d3f926f220d6e22c16" },
};

const std = @import("std");
