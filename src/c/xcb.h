//! XCB protocol headers translated once for every x11 module.
//!
//! Mirrors the single translation unit `src/core/x11/xcb.zig` re-exports, so
//! the x11 layer keeps naming protocol types through one place.

#include <xcb/xcb.h>
// Provides xcb_poll_for_reply, used by the request module's poll-first reply
// collection.
#include <xcb/xcbext.h>
// Provides randr refresh-rate detection used by display/hz.zig and bar pacing.
#include <xcb/randr.h>
// Provides xcb_xkb_id (XKB extension opcode lookup) and
// xcb_xkb_per_client_flags, used to enable detectable auto-repeat so a held
// key's autorepeat stops emitting interleaved KeyRelease (see XkbState.init).
#include <xcb/xkb.h>
