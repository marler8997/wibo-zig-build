/* macOS's <sys/syscall.h>, which zig's macOS headers don't have. wibo includes it everywhere but
 * uses it (SYS_* numbers) only on Linux, so on macOS it only has to exist. */
#pragma once
