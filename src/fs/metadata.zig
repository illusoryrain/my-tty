const builtin = @import("builtin");
const impl = if (builtin.os.tag == .windows)
    @import("metadata_win.zig")
else
    @import("metadata_posix.zig");

pub const FileMeta = impl.FileMeta;
pub const StagedFile = impl.StagedFile;
pub const stageWrite = impl.stageWrite;
pub const finishStaged = impl.finishStaged;
pub const ensureRegularOrMissing = impl.ensureRegularOrMissing;
pub const existingMeta = impl.existingMeta;

test {
    _ = impl;
}
