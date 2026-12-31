//! 单元测试入口。
//!
//! 只 import 不依赖内嵌前端的模块，因此可以直接：
//!
//!     zig test src/tests.zig
//!
//! 不需要任何自定义 build step。

const std = @import("std");

test {
    _ = @import("config.zig");
    _ = @import("log.zig");
    _ = @import("pty.zig");
    _ = @import("ssh.zig");
    _ = @import("ssh/wire.zig");
    _ = @import("ssh/keys.zig");
    _ = @import("ssh/sftp.zig");
    _ = @import("ssh/transport.zig");
    _ = @import("ssh/conn.zig");
    _ = @import("ssh/known_hosts.zig");
    _ = @import("ssh/config.zig");
    _ = @import("ssh/glob.zig");
    _ = @import("ssh/agent.zig");
    _ = @import("ssh/fuzz_tests.zig");
    _ = @import("ssh/tests.zig");
    _ = @import("session_manager.zig");
    _ = @import("session_state.zig");
    _ = @import("http_request.zig");
    _ = @import("http/peer.zig");
    _ = @import("http/connection_pool.zig");
    _ = @import("compression.zig");
    _ = @import("content_hash.zig");
    _ = @import("file_io.zig");
    _ = @import("auth.zig");
    _ = @import("fs/api.zig");
    _ = @import("fs/paths.zig");
    _ = @import("fs/metadata.zig");
    _ = @import("term/websocket.zig");
    std.testing.refAllDecls(@This());
}
