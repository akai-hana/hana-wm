//! POSIX/libc headers hana's Zig sources call into directly.
//!
//! One translation unit for every libc binding the tree uses. Kept as a real
//! header so `zig build` can translate it once (build.zig's `buildCModules`)
//! and every importer shares the result; @cImport no longer exists as a
//! builtin.

#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <signal.h>
#include <poll.h>
#include <sys/prctl.h>
#include <time.h>
