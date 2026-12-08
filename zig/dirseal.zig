//! Directory sealing delegated to `zig_common.dirseal`.
const common = @import("zig_common");
const impl = common.dirseal;

pub const Error = impl.Error;
pub const Ticket = impl.Ticket;
pub const Hold = impl.Hold;

pub const arm = impl.arm;
pub const writeListsBack = impl.writeListsBack;
pub const syncFd = impl.syncFd;
pub const restore = impl.restore;
pub const commit = impl.commit;
pub const holdDirectory = impl.holdDirectory;
pub const writeHeld = impl.writeHeld;
pub const restoreNamed = impl.restoreNamed;
pub const dropNamed = impl.dropNamed;
pub const flushRestored = impl.flushRestored;
pub const finishTree = impl.finishTree;
pub const finishPath = impl.finishPath;
pub const restoreOwnJournal = impl.restoreOwnJournal;
