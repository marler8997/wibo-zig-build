/* What wibo uses of macOS's <architecture/i386/table.h>, which zig's macOS headers don't have:
 * x86 code and data segment descriptors (their layout is the CPU's) and their constants. */
#pragma once

#define USER_PRIVILEGE 3

#define DESC_GRAN_BYTE 0
#define DESC_GRAN_PAGE 1

#define DESC_CODE_EXEC 0x18
#define DESC_CODE_READ 0x1a
#define DESC_CODE_16B 0
#define DESC_CODE_32B 1

#define DESC_DATA_RONLY 0x10
#define DESC_DATA_WRITE 0x12
#define DESC_DATA_16B 0
#define DESC_DATA_32B 1

struct code_desc {
	unsigned short limit00;
	unsigned short base00;
	unsigned char base16;
	unsigned char type : 5, /* with the S (code or data) bit */
		dpl : 2,
		present : 1;
	unsigned char limit16 : 4,
		: 2, /* available, long mode */
		opsz : 1,
		granular : 1;
	unsigned char base24;
};

struct data_desc {
	unsigned short limit00;
	unsigned short base00;
	unsigned char base16;
	unsigned char type : 5,
		dpl : 2,
		present : 1;
	unsigned char limit16 : 4,
		: 2,
		stksz : 1,
		granular : 1;
	unsigned char base24;
};

_Static_assert(sizeof(struct code_desc) == 8, "a descriptor is 8 bytes");
_Static_assert(sizeof(struct data_desc) == 8, "a descriptor is 8 bytes");
