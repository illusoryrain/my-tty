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
    _ = @import("pty.zig");
    _ = @import("ssh.zig");
    _ = @import("session_manager.zig");
    _ = @import("session_state.zig");
    _ = @import("http_request.zig");
    _ = @import("http/connection_pool.zig");
    _ = @import("compression.zig");
    _ = @import("content_hash.zig");
    _ = @import("auth.zig");
    _ = @import("fs/api.zig");
    _ = @import("fs/paths.zig");
    _ = @import("fs/metadata.zig");
    _ = @import("term/websocket.zig");
    std.testing.refAllDecls(@This());
}
