//! compile DLL SOURCE OUT: compiles SOURCE's main as cs_5_0 with d3dcompiler_47.dll (DLL). A
//! Windows program with no C runtime, so all it asks of wibo is kernel32 and what the DLL needs.

pub export fn wWinMainCRTStartup() callconv(.winapi) noreturn {
    var command_line: []const u16 = std.mem.span(GetCommandLineW());
    _ = nextArg(&command_line); // this program
    const dll_path = nextArg(&command_line) orelse fatal("usage: compile DLL SOURCE OUT", .{});
    const source_path = nextArg(&command_line) orelse fatal("usage: compile DLL SOURCE OUT", .{});
    const out_path = nextArg(&command_line) orelse fatal("usage: compile DLL SOURCE OUT", .{});

    const dll = LoadLibraryW(dll_path) orelse fatalFile("load", dll_path);
    const d3dCompile: D3DCompile = @ptrCast(GetProcAddress(dll, "D3DCompile") orelse fatalFile("find D3DCompile in", dll_path));

    const source = readFile(source_path);
    // the path includes are relative to, and errors name
    var name_buf: [4096]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&name_buf, "{f}", .{std.unicode.fmtUtf16Le(source_path)}, 0) catch fatal("SOURCE's path is too long", .{});

    var code: ?*Blob = null;
    var errors: ?*Blob = null;
    const hr = d3dCompile(source.ptr, source.len, name, null, standard_file_include, "main", "cs_5_0", optimization_level3, 0, &code, &errors);
    if (errors) |e| writeAll(GetStdHandle(std_error_handle), e.bytes());
    if (hr < 0) fatal("D3DCompile failed, hresult 0x{x}", .{@as(u32, @bitCast(hr))});

    const out = CreateFileW(out_path, generic_write, 0, null, create_always, file_attribute_normal, null);
    if (out == invalid_handle) fatalFile("create", out_path);
    writeAll(out, code.?.bytes());
    if (CloseHandle(out) == 0) fatalFile("close", out_path);
    ExitProcess(0);
}

/// The next argument, terminated in place. Handles the quotes around paths with spaces, but not
/// escaped ones, which paths don't have.
fn nextArg(command_line: *[]const u16) ?[:0]const u16 {
    var rest = @constCast(command_line.*);
    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    if (rest.len == 0) return null;
    const quoted = rest[0] == '"';
    if (quoted) rest = rest[1..];
    const len = std.mem.indexOfScalar(u16, rest, if (quoted) '"' else ' ') orelse
        if (quoted) fatal("unterminated quote in the command line", .{}) else rest.len;
    // (the command line itself ends with a 0)
    command_line.* = if (len == rest.len) &.{} else rest[len + 1 ..];
    rest.ptr[len] = 0;
    return rest.ptr[0..len :0];
}

fn readFile(path: [:0]const u16) []const u8 {
    const file = CreateFileW(path, generic_read, file_share_read, null, open_existing, file_attribute_normal, null);
    if (file == invalid_handle) fatalFile("open", path);
    var buf: [*]u8 = @ptrCast(HeapAlloc(GetProcessHeap(), 0, max_source) orelse fatalFile("allocate for", path));
    var len: u32 = 0;
    if (ReadFile(file, buf, max_source, &len, null) == 0) fatalFile("read", path);
    if (len == max_source) fatal("SOURCE is bigger than {} bytes", .{max_source - 1});
    if (CloseHandle(file) == 0) fatalFile("close", path);
    return buf[0..len];
}

fn writeAll(file: isize, bytes: []const u8) void {
    var written: u32 = 0;
    if (WriteFile(file, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or written != bytes.len) ExitProcess(2);
}

fn fatalFile(what: []const u8, path: []const u16) noreturn {
    const e = GetLastError();
    fatal("{s} '{f}' failed, error={}", .{ what, std.unicode.fmtUtf16Le(path), e });
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [8192]u8 = undefined;
    writeAll(GetStdHandle(std_error_handle), std.fmt.bufPrint(&buf, "compile: " ++ fmt ++ "\n", args) catch "compile: failed, with an error too long to show\n");
    ExitProcess(1);
}

const max_source = 64 * 1024;

const Blob = extern struct {
    vtable: *const extern struct {
        QueryInterface: *const anyopaque,
        AddRef: *const anyopaque,
        Release: *const anyopaque,
        GetBufferPointer: *const fn (*Blob) callconv(.winapi) [*]const u8,
        GetBufferSize: *const fn (*Blob) callconv(.winapi) usize,
    },
    fn bytes(blob: *Blob) []const u8 {
        return blob.vtable.GetBufferPointer(blob)[0..blob.vtable.GetBufferSize(blob)];
    }
};
const D3DCompile = *const fn (
    source: [*]const u8,
    source_len: usize,
    source_name: [*:0]const u8,
    defines: ?*const anyopaque,
    include: *anyopaque,
    entry: [*:0]const u8,
    target: [*:0]const u8,
    flags1: u32,
    flags2: u32,
    code: *?*Blob,
    errors: *?*Blob,
) callconv(.winapi) i32;
/// D3D_COMPILE_STANDARD_FILE_INCLUDE
const standard_file_include: *anyopaque = @ptrFromInt(1);
/// D3DCOMPILE_OPTIMIZATION_LEVEL3
const optimization_level3 = 1 << 15;

const invalid_handle: isize = -1;
const std_error_handle: u32 = @bitCast(@as(i32, -12));
const generic_read = 0x80000000;
const generic_write = 0x40000000;
const file_share_read = 1;
const create_always = 2;
const open_existing = 3;
const file_attribute_normal = 0x80;

extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?*anyopaque) callconv(.winapi) isize;
extern "kernel32" fn ReadFile(file: isize, buf: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(file: isize, buf: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(handle: isize) callconv(.winapi) i32;
extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) isize;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn GetProcessHeap() callconv(.winapi) *anyopaque;
extern "kernel32" fn HeapAlloc(heap: *anyopaque, flags: u32, len: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ExitProcess(code: u32) callconv(.winapi) noreturn;

const std = @import("std");
