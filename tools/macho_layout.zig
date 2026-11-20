//! macho_layout IN OUT: gives a wibo that zig linked for macOS the layout wibo's CMake build gets
//! from ld64's flags, which zig's linker doesn't take (-segaddr, -segprot, -image_base, -no_pie).
//!
//! wibo needs its code below 4GB (32-bit guest code calls it) and the 2GB below that reserved at
//! load time, before anything else can map there:
//!
//!   __PAGEZERO  0x0        - 0x1000
//!   RESV32      0x1000     - 0x7E000000  no access (setup.S's .zerofill), mapped over by wibo
//!   __TEXT ...  0x7E001000 -             not slid (no MH_PIE)
//!
//! Zig is given a page zero ending at 0x7E001000, so it lays the image out from there: __TEXT,
//! data, RESV32, __LINKEDIT. This shrinks the page zero, gives RESV32 the addresses that frees,
//! moves __LINKEDIT to where RESV32 was, and clears MH_PIE. The load commands stay in their order,
//! as in wibo's releases: dyld lets an x86_64 program that isn't MH_PIE have segments out of
//! address order. (A page zero can't be the reservation: the kernel makes it unmappable.)

const page_zero_end = 0x1000;
const image_base = 0x7E001000;
const reserve_end = 0x7E000000;

pub fn main(init: std.process.Init.Minimal) !void {
    var arena_instance: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    const arena = arena_instance.allocator();
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .environ = init.environ, .argv0 = .init(init.args) });
    const io = threaded.io();

    var args = try init.args.iterateAllocator(arena);
    _ = args.skip();
    const in_path = args.next() orelse fatal("usage: macho_layout IN OUT", .{});
    const out_path = args.next() orelse fatal("usage: macho_layout IN OUT", .{});
    const cwd = std.Io.Dir.cwd();
    const data = cwd.readFileAlloc(io, in_path, arena, .unlimited) catch |e| fatal("read file '{s}' failed with {t}", .{ in_path, e });

    var header = read(macho.mach_header_64, data, 0);
    if (header.magic != macho.MH_MAGIC_64 or header.filetype != macho.MH_EXECUTE) fatal("'{s}' isn't a 64-bit Mach-O executable", .{in_path});

    var segments: std.ArrayList(usize) = .empty;
    var symtab: ?macho.symtab_command = null;
    var offset: usize = @sizeOf(macho.mach_header_64);
    for (0..header.ncmds) |_| {
        const lc = read(macho.load_command, data, offset);
        switch (lc.cmd) {
            .SEGMENT_64 => segments.append(arena, offset) catch @panic("OOM"),
            .SYMTAB => symtab = read(macho.symtab_command, data, offset),
            .CODE_SIGNATURE => fatal("'{s}' is signed, which rewriting it would invalidate", .{in_path}),
            else => {},
        }
        offset += lc.cmdsize;
    }

    const page_zero_offset = segments.items[0];
    const linkedit_offset = segments.items[segments.items.len - 1];
    const resv_offset = segments.items[segments.items.len - 2];
    var page_zero = read(macho.segment_command_64, data, page_zero_offset);
    if (!std.mem.eql(u8, page_zero.segName(), "__PAGEZERO") or page_zero.vmaddr != 0 or page_zero.vmsize != image_base)
        fatal("'{s}' doesn't start with a __PAGEZERO ending at 0x{x} (pagezero_size)", .{ in_path, image_base });
    var linkedit = read(macho.segment_command_64, data, linkedit_offset);
    var resv = read(macho.segment_command_64, data, resv_offset);
    if (!std.mem.eql(u8, linkedit.segName(), "__LINKEDIT") or !std.mem.eql(u8, resv.segName(), "RESV32"))
        fatal("'{s}' ends with segments {s} and {s}, not RESV32 (setup.S's) and __LINKEDIT", .{ in_path, resv.segName(), linkedit.segName() });
    if (resv.nsects != 1 or resv.filesize != 0 or resv.vmsize != reserve_end - page_zero_end)
        fatal("'{s}''s RESV32 isn't one zerofill section of 0x{x} bytes", .{ in_path, reserve_end - page_zero_end });
    const resv_section_offset = resv_offset + @sizeOf(macho.segment_command_64);
    var resv_section = read(macho.section_64, data, resv_section_offset);
    const resv_old_addr = resv_section.addr;

    page_zero.vmsize = page_zero_end;
    write(data, page_zero_offset, page_zero);
    // (nothing refers to __LINKEDIT by address)
    linkedit.vmaddr = resv.vmaddr;
    write(data, linkedit_offset, linkedit);
    resv.vmaddr = page_zero_end;
    resv.fileoff = 0;
    resv.maxprot = .{};
    resv.initprot = .{};
    write(data, resv_offset, resv);
    resv_section.addr = page_zero_end;
    write(data, resv_section_offset, resv_section);
    header.flags &= ~@as(u32, macho.MH_PIE);
    write(data, 0, header);

    // _wibo_reserve, RESV32's symbol
    if (symtab) |st| for (0..st.nsyms) |i| {
        const o = st.symoff + i * @sizeOf(macho.nlist_64);
        var sym = read(macho.nlist_64, data, o);
        if (sym.n_sect == 0 or sym.n_value != resv_old_addr) continue;
        sym.n_value = page_zero_end;
        write(data, o, sym);
    };

    // what the kernel and dyld check: no two segments overlap, and those with something in the
    // file are in its order
    var last_fileoff: u64 = 0;
    for (segments.items, 0..) |a_offset, i| {
        const a = read(macho.segment_command_64, data, a_offset);
        for (segments.items[0..i]) |b_offset| {
            const b = read(macho.segment_command_64, data, b_offset);
            if (a.vmaddr < b.vmaddr + b.vmsize and b.vmaddr < a.vmaddr + a.vmsize) fatal("rewriting '{s}' left {s} at 0x{x} and {s} at 0x{x} overlapping", .{ in_path, a.segName(), a.vmaddr, b.segName(), b.vmaddr });
        }
        if (a.filesize == 0) continue;
        if (a.fileoff < last_fileoff) fatal("rewriting '{s}' left {s} at file offset 0x{x}, before the segment before it (0x{x})", .{ in_path, a.segName(), a.fileoff, last_fileoff });
        last_fileoff = a.fileoff;
    }

    const out = cwd.createFile(io, out_path, .{ .permissions = .executable_file }) catch |e| fatal("create file '{s}' failed with {t}", .{ out_path, e });
    defer out.close(io);
    out.writeStreamingAll(io, data) catch |e| fatal("write file '{s}' failed with {t}", .{ out_path, e });
}

fn read(comptime T: type, data: []const u8, offset: usize) T {
    var value: T = undefined;
    @memcpy(std.mem.asBytes(&value), data[offset..][0..@sizeOf(T)]);
    return value;
}

fn write(data: []u8, offset: usize, value: anytype) void {
    @memcpy(data[offset..][0..@sizeOf(@TypeOf(value))], std.mem.asBytes(&value));
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("macho_layout: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const macho = std.macho;
const std = @import("std");
