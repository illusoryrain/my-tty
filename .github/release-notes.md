### 变更

- 全量代码审查修复：SSH 客户端、Windows ConPTY、HTTP/文件 API、前端与发布流程。
- SSH 密钥交换/认证拆分为 `conn_auth.zig`，SFTP 操作拆分为 `sftp_client.zig`；统一主机密钥校验、认证回复与 SFTP 状态请求流程。
- 新增中文/英文界面国际化（按浏览器语言或 `?lang=zh|en` 切换），并补齐弹窗焦点陷阱、标签页/分隔条键盘操作与对比度。
- 前端消除全部模块循环依赖，拆出 `state.js`、`auth-state.js`、`prompt.js`、`paths.js`、`pane-bar.js`，`createPane` 拆分为独立辅助函数。
- 登录密码存储改为 Argon2id 加盐哈希；版本号唯一来源改为 `build.zig.zon` 编译期注入。
- Release 自动附加自上一 tag 以来的提交记录，并新增 Windows x64 zip 发布包；CI 新增 `windows-latest` 任务与 `aarch64-windows` 交叉编译。
- 内嵌 ConPTY 更新为稳定版 `1.25.261109001`（x64 + arm64），支持 32 位 shell 的 cwd 读取、路径缓存与大块写入超时取消。

### 修复

- 修复 SSH `ConnectTimeout` 触发 Zig 标准库 panic、`sftpList` 句柄释放后使用、ProxyJump 复用目标密码、主机证书指纹与写入 CA 不一致等问题。
- SSH 密码/私钥/派生密钥/WebSocket 密码缓冲用后擦除；chacha20 序号耗尽前拒绝继续发包；处理 `CHANNEL_EXTENDED_DATA`、`exit-status` 与服务器断连原因。
- 修复 ConPTY 被撤回版本在无 AVX CPU 上的崩溃、Job Object 未随进程关闭回收、`hpc` resize 竞态与 Windows 停止时的 join 卡死。
- 修复 SSH 弹窗取消竞态、`?debug=1` 暴露连接密码、多分屏重复认证探测与 401 处理。
- 修复 CSP `connect-src` 过宽、`/api/fs` 未知 IO 错误无日志、归档跳过不可读文件无提示、`pty_idle_minutes=0` 文档矛盾等问题。
- 修复 Windows 32 位 shell 的 PEB 偏移、PowerShell sidecar 残留、SFTP 缺失导致远程终端无法打开，以及默认 shell 为 fish/csh 时启动命令语法错误。
- 恢复编辑器 `Esc` 关闭标签页的既有行为并通过全部浏览器回归。
