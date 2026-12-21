//! PTY 平台入口：Linux 使用 /dev/ptmx，Windows 使用 ConPTY。
const builtin = @import("builtin");
const impl = if (builtin.os.tag == .windows) @import("pty_windows.zig") else @import("pty_posix.zig");

pub const Pty = impl.Pty;
pub const EnvVar = impl.EnvVar;
pub const SpawnOptions = impl.SpawnOptions;
pub const SpawnError = impl.SpawnError;
pub const Handle = impl.Handle;
pub const ProcessId = impl.ProcessId;
pub const invalid_handle = impl.invalid_handle;
pub const Duplex = impl.Duplex;
pub const WaitResult = impl.WaitResult;
pub const spawn = impl.spawn;
pub const resize = impl.resize;
pub const writeAll = impl.writeAll;
pub const read = impl.read;
pub const readBlocking = impl.readBlocking;
pub const reap = impl.reap;
pub const resolveHome = impl.resolveHome;
pub const createDuplex = impl.createDuplex;
pub const closeHandle = impl.closeHandle;
pub const closePseudoConsole = impl.closePseudoConsole;
pub const terminateHandle = impl.terminateHandle;
pub const releaseHandle = impl.releaseHandle;
pub const isValid = impl.isValid;
pub const waitReadable = impl.waitReadable;
pub const waitHandleEvent = impl.waitHandleEvent;
pub const hasMoreReadable = impl.hasMoreReadable;
pub const readCwd = impl.readCwd;

test {
    _ = impl;
}
