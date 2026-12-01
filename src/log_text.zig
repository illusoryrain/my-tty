//! 日志文本转义：避免请求路径里的控制字符伪造 journal 行。

const std = @import("std");

/// 写日志前把控制字符替换掉，防止请求路径里的换行伪造 journal 行。
pub fn logText(buf: []u8, raw: []const u8) []const u8 {
    const n = @min(raw.len, buf.len);
    for (raw[0..n], 0..) |c, i| buf[i] = if (c < 0x20 or c == 0x7f) '?' else c;
    return buf[0..n];
}
