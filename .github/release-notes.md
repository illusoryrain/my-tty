### 变更

- 发布包新增 Windows ARM64（`aarch64-windows`）zip，与 Windows x64 包一起由 release workflow 构建和发布。
- 运行时日志统一为 UTC 时间戳 + 级别 + 组件 + `key=value` 字段，启动、退出、认证、HTTP 与文件操作日志格式一致。
- Windows 内嵌 OpenConsole 改为从 `microsoft/terminal` `v1.25.2733.0` 源码重新构建并应用 `VtIo::Initialize` 顺序修复补丁；CI 新增 Windows ConPTY 会话 smoke 测试。

### 修复

- 修复 Windows 首个 ConPTY 客户端在 `VtIo` 初始化完成前接入导致 VT I/O 永久不启动的竞态（microsoft/terminal#20970），移除启动等待/重试绕过。
- 修复 Windows Ctrl+C 退出流程：恢复父进程屏蔽的 Ctrl+C 处理，重复按 Ctrl+C 立即退出，退出时不再等待卡住的连接/泵线程。
- 安全加固：未 attach 的 WebSocket 也绑定登录会话并在注销/过期时关闭；`attachRemote` 建立会话前复核登录会话并统一连接所有权；登录 Argon2 校验串行化，敏感请求体和密码用后清零；已认证 API 默认设置请求总时限。
- 本地文件 API 以 `O_NONBLOCK|O_NOFOLLOW` 打开并校验 fd 类型，FIFO/设备不再阻塞工作线程；归档与目录列表将符号链接、不可读项和非 UTF-8 名称也计入上限，避免无界扫描和内存增长。
- SSH 实现真实的 `ConnectTimeout`（POSIX 非阻塞 connect + poll，Windows AFD connect + 事件等待）；握手、kex、认证、通道和 SFTP 等待使用绝对截止时间；限制 SFTP 流水线深度、远端删除深度/条目数以及终端/SFTP 缓冲大小；修复畸形 PEM 切片越界和 SFTP 重复响应句柄泄漏。
- 修复 Windows 泵线程大缓冲导致的栈溢出、`pty.writeAll` 小块写入或回退路径永久阻塞、子进程 PEB 指针加法溢出、`Session.master` 跨线程数据竞争，以及旧连接关闭误杀已被接管的会话。
- 前端弹窗关闭后清空输入框，避免密码/口令残留在隐藏 DOM；`?debug=1` 的调试 Proxy 同时屏蔽属性描述符和键枚举，无法再读取 SSH 密码。
