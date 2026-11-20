/* What wibo uses of macOS's <i386/user_ldt.h>, which zig's macOS headers don't have: an LDT
 * entry and the call that installs it (in libSystem). */
#pragma once

#include <architecture/i386/table.h>

union ldt_entry {
	struct code_desc code;
	struct data_desc data;
};

#ifdef __cplusplus
extern "C" {
#endif
int i386_get_ldt(int start_sel, union ldt_entry *descs, int num_sels);
int i386_set_ldt(int start_sel, const union ldt_entry *descs, int num_sels);
#ifdef __cplusplus
}
#endif
