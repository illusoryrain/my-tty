# my-tty

[English](README.en.md)

单二进制的 Web 终端：Zig 提供 HTTP/WebSocket 与 Linux PTY / Windows ConPTY，
浏览器用 xterm.js 的 **DOM 渲染器**显示终端。静态资源在编译期打进二进制，运行时
不需要 Node/npm。界面文案支持中文/英文（按浏览器语言或 `?lang=en` / `?lang=zh`）。

当前状态：

| 能力 | 状态 |
|---|---|
| 登录认证（弹窗登录 / 7 天会话 / 空闲超时 / 注销） | ✅ |
| 连接上限、Origin 校验、优雅退出 | ✅ |
| WebSocket ⇄ PTY，真实 shell（Linux PTY / Windows ConPTY） | ✅ |
| 内置会话保持（刷新/断线自动重连，回到同一 shell，增量回放） | ✅ |
| 多标签页，每个标签页独立 1–4 分屏、可拖拽分栏 | ✅ |
| 字号调节 | ✅ |
| 远程 SSH：从 `~/.ssh/config` 列出主机，弹窗添加并连接（内置客户端，不调用系统 `ssh`） | ✅ |
| 终端搜索 / 链接 / 移动端按键条 | ✅ |
| 文件管理、文本编辑、上传（单次 PUT）/ 下载 / 目录 tar | ✅ |
| 配置文件 / 环境变量 / 命令行三层配置 | ✅ |

## 构建与运行

```sh
zig build                    # Debug：带调试信息，体积大，仅本地调试用
zig test src/tests.zig
./zig-out/bin/my-tty --port 7387 --password 'my-tty-please-change-this'
# 浏览器打开 http://127.0.0.1:7387/ ，在弹窗里输入密码

./scripts/build-release.sh                # 发布：ReleaseSafe + strip，约 3.9 MiB
./scripts/build-release.sh aarch64-linux  # 交叉编译到 ARM64
zig build -Dtarget=x86_64-windows -Doptimize=safe  # Windows x64（ConPTY）
zig build -Dtarget=aarch64-windows -Doptimize=safe # Windows ARM64（ConPTY）
```

`build-release.sh` 等价于 `zig build -Doptimize=safe -Dstrip=true`，可以带一个
Zig target 参数交叉编译（`aarch64-linux`、`arm-linux-musleabihf` 等），不需要
宿主机的 `strip` 认识目标格式。部署时用这个 strip 过的二进制，不要装十几 MiB
的 Debug 版本。

正式 release 由 GitHub Actions 在打 `v*` tag 时构建：x86_64 和 aarch64 两个 Linux
静态二进制，以及 `windows-x86_64`、`windows-aarch64` 两个 zip 包；Linux 包在对应的
原生 runner 上编译并直接跑一次 `--check-config`，Windows 包在 Ubuntu runner 上交叉
编译，再自动创建 release。CI 里显式传 `-Dtarget`，用的是该架构的 CPU baseline，
避免把 runner 的指令集特性带进发布包。32 位 ARM 没有原生 runner，需要的话可以用
上面的交叉编译参数自行构建。

前端资源在编译期嵌入，启动时把可压缩资源预压缩成 gzip；WOFF2 字体已经压缩，按原样内嵌，并生成
本进程唯一的 ETag。入口脚本、样式和字体的引用会带上内容哈希（`/app.js?v=…`），
这类 URL 以 `immutable` 强缓存一年，打开页面不再逐个发 304 校验；内容一变 URL 就变。
前端 JS 是原生 ES module，整组模块共享统一版本号，模块间的相对 import 也会改写成
`./xxx.js?v=…`，刷新页面无需逐个校验。页面本身和不带版本号的 URL 仍走 `no-cache` +
ETag，命中回 304，重启后自动失效。
大于 1 KiB 的 JSON API 响应同样按需 gzip（大目录列表、文本读取收益最大），
客户端不支持时自动回退明文。

不传 `--password` 时会随机生成一个，并打印到终端；重启会更换。

指定 shell：

```sh
./zig-out/bin/my-tty --shell /bin/zsh --password 'my-tty-please-change-this'
```

终端里的 shell 是 **login shell**：家目录和身份按当前运行用户的 `/etc/passwd`
解析，不单靠 `$HOME`，所以 systemd、`rc.local`、cron 这类 HOME 可能缺失、
或 `sudo`/`su` 残留别人 HOME 的启动方式也能从正确的家目录开始。
它会像 SSH 登录一样加载 `/etc/profile`、`~/.profile`（以及 zsh 的对应文件）
和 `/etc/environment`，`PATH`、`EDITOR` 等变量不会丢；`--shell` 同时写入
`$SHELL`。显式设置且可访问的 `$HOME` 仍然优先，方便临时目录和测试。

## 配置

优先级：**默认值 < 配置文件 < 环境变量 < 命令行**。
默认读取 `./my-tty.json`（不存在则跳过）。

```json
{
  "host": "127.0.0.1",
  "port": 7387,
  "shell": "/bin/bash",
  "password": "replace-with-a-long-random-password",
  "session_ttl_days": 7,
  "session_idle_hours": 24,
  "max_tcp_connections": 0,
  "max_terminals": 0,
  "pty_idle_minutes": 30
}
```

环境变量：`MYTTY_CONFIG`、`MYTTY_HOST`、`MYTTY_PORT`、`MYTTY_SHELL`、
`MYTTY_PASSWORD`、`MYTTY_SESSION_TTL_DAYS`、`MYTTY_SESSION_IDLE_HOURS`、
`MYTTY_MAX_TCP_CONNECTIONS`、`MYTTY_MAX_TERMINALS`、`MYTTY_PTY_IDLE_MINUTES`。
`max_tcp_connections` 限制并发 TCP 连接（HTTP + WebSocket），`max_terminals`
限制同时存活的终端（PTY/shell）。两者默认都是 `0`，表示不限制：连接和终端数
由部署层（ulimit、cgroup、反向代理、内存）决定。需要硬上限时再设正整数，
应用不会强加 64/16 之类的默认值。旧配置键 `max_connections` / `max_sessions`、
环境变量 `MYTTY_MAX_CONNECTIONS` / `MYTTY_MAX_SESSIONS`、参数
`--max-connections` / `--max-sessions` 仍作为兼容别名接受。
完整参数见 `my-tty --help`；仓库里有一份 `my-tty.example.json`。
`my-tty --check-config` 只校验配置，不启动服务。

## 验证发布包

从 GitHub Releases 下载对应架构的归档和 `SHA256SUMS`：Linux 为
`my-tty-<version>-<arch>-linux.tar.gz`，Windows 为
`my-tty-<version>-windows-<arch>.zip`（`arch` 为 `x86_64` 或 `aarch64`），
先校验再解压：

```sh
sha256sum -c SHA256SUMS --ignore-missing
tar -xzf my-tty-<version>-<arch>-linux.tar.gz   # Linux
unzip my-tty-<version>-windows-<arch>.zip       # Windows
```

`my-tty --version` 应输出与 tag 一致的版本号。

## 作为 systemd 服务

仓库里有 `deploy/my-tty.service`。它是普通的 systemd unit：单二进制直接跑，
不用 Docker、不用容器、不需要任何运行时依赖。

unit 里的 `User=my-tty`、`Group=my-tty`、`WorkingDirectory=/srv/work` 都要求
这个用户、组和目录已经存在。先创建它们，再启用服务：

```sh
./scripts/build-release.sh              # 先构建 ReleaseSafe + strip
sudo install -Dm755 zig-out/bin/my-tty /usr/local/bin/my-tty
sudo useradd --system --user-group --create-home --home-dir /srv/work --shell /bin/bash my-tty
sudo install -d -o my-tty -g my-tty -m 750 /srv/work
sudo install -d -o root -g my-tty -m 750 /etc/my-tty
sudo install -m640 -o root -g my-tty my-tty.example.json /etc/my-tty/my-tty.json
sudoedit /etc/my-tty/my-tty.json        # 至少改 password / shell
sudo install -Dm644 deploy/my-tty.service /etc/systemd/system/my-tty.service
sudo systemctl daemon-reload
sudo systemctl enable --now my-tty
journalctl -u my-tty -f
```

- 密码放在 `/etc/my-tty/my-tty.json`（`0640 root:my-tty`），不要写进 `ExecStart`，
  否则会出现在 `ps` 和 journal 里。
- 服务以专用用户 `my-tty` 运行，家目录是 `/srv/work`；终端里能做的事都以该用户权限为准。
  `WorkingDirectory` 只是进程 cwd；shell 从 `/etc/passwd` 里该用户的家目录启动
  （不依赖 `$HOME`），文件面板从 `/` 开始。
- 启动前会先执行 `--check-config`，配置有问题时直接失败，不会带着坏配置跑。
- 默认只监听 `127.0.0.1`；需要远程访问用 SSH 端口转发或外部反向代理，TLS 不在本项目里。
- 停止时 `KillMode=mixed` 只给主进程发 SIGTERM，由程序自己回收所有 PTY。

### 直接用 root 运行（可选）

如果机器只有你一个人用，并且希望登录后终端直接就是 root（不用 sudo），可以跳过专用用户：

```sh
sudo install -d -m 700 /etc/my-tty
sudo install -m 600 my-tty.example.json /etc/my-tty/my-tty.json
sudoedit /etc/my-tty/my-tty.json        # 至少改 password / shell
```

把 unit 里的 `User=my-tty` 改成 `User=root`，并删掉 `Group=` 和 `WorkingDirectory=`（或确保 `/srv/work` 存在）：

```ini
[Service]
Type=simple
User=root
ExecStartPre=/usr/local/bin/my-tty --config /etc/my-tty/my-tty.json --check-config
ExecStart=/usr/local/bin/my-tty --config /etc/my-tty/my-tty.json
```

这样 PTY 和文件 API 都是 root 权限，等价于直接用 root SSH 登录。不要保留 `User=my-tty` 却不创建该用户；root 模式下也不要启用 `ProtectSystem`/`PrivateTmp` 之类会限制终端的沙箱选项。

## 登录认证

- 页面打开后先出现登录弹窗；未登录时终端、文件 API、WebSocket 全部拒绝。
- 密码只保存在服务端配置里，浏览器拿到的是随机会话 Cookie：
  `HttpOnly; SameSite=Strict; Path=/`，反向代理以 HTTPS 终止时自动加 `Secure`。
- 会话默认 **7 天**，由 `--session-ttl-days` 调整（1–365）；空闲超时默认 24 小时，
  由 `--session-idle-hours` 调整（0 关闭）。页面开着时每 5 分钟自动请求一次
  `/api/auth/status` 保持会话活跃：终端里敲键盘走 WebSocket，本身不算 HTTP 请求，
  没有这个心跳时长期不刷新页面会在空闲超时后失效。
- 网络暂时不通（手机刚解锁、Wi-Fi 正在重连）不会弹“请重新登录”：页面会静默退避重试，
  恢复后直接进入。只有服务端明确返回 401 才要求重新输入密码。
- “注销”（PC 左侧图标栏 / 移动端顶栏）会同时清除服务端会话与 Cookie；所有终端随之关闭。
- 会话只存在内存中，进程重启后需要重新登录；一次性 WS 票据 30 秒失效。
  终端会话同样是内存态，进程重启后 shell 不会保留。
- 并发连接数默认不限制；`max_tcp_connections > 0` 时才启用显式上限。

## 文件管理与编辑

左侧“文件”面板从 `/` 开始，可以浏览整个文件系统。面板宽度可以拖拽调整，
双击分隔条恢复默认宽度，设置会记在浏览器里。目录以树状显示，点目录名
选中并展开，点前面的三角形折叠/展开；文件树只渲染视口附近的行，几千项的
目录滚动也不会卡；新建、上传默认落在当前选中的目录，
顶部面包屑可以直接跳到某一层。终端里 `cd` 或执行 `pwd` 后，文件面板会自动跳到
shell 当前所在目录。
刷新按钮旁的目录跟随开关默认开启，关闭后终端 cwd 不再移动文件树，重新开启会
立即对齐到 shell 当前目录；开关状态记在浏览器里。
支持新建文件/目录、重命名、递归删除、上传/下载，
以及纯文本编辑（≤1 MiB，`Ctrl+S` 保存）。新建、新建目录和重命名都使用页面内
弹窗输入名称，不调用浏览器原生 `prompt`。
上传可以点 ⇪、拖进面板，或拖到某个目录行；文件以单次 PUT 发送，带进度条和
取消，单个文件上限 64 MiB。网络中断后需要重新上传，不做断点续传。
上传中的临时文件权限为 `0600`；覆盖已有文件时完成后恢复原 mode/owner/xattr。
新建文件遵循进程 umask（仓库提供的 systemd unit 是 `0077`，因此默认 `0600`；
手动以 `0022` 运行时通常是 `0644`）。
下载流式响应、带 `Content-Disposition: attachment`；目录可以下载成 `.tar`。
单次列目录最多返回 1 万条（前端提示已截断）；目录归档最多 5 万条/8 GiB，
超出时会停止追加并写入 `MY-TTY-TRUNCATED.txt`，不会生成损坏的 tar。
路径参数一律相对 `/`，会拒绝绝对路径和 `..`；符号链接不做限制。
HTTP API：`GET /api/fs/list|read|download`、`PUT /api/fs/write|upload`、
`POST /api/fs/mkdir|rename`、`DELETE /api/fs/delete`。
`read` 会返回内容哈希 `version`；`write` 带上 `base=<version>` 时，若文件在此期间
被改动或删除则返回 `409 {"error":"modified_on_disk"}` 且不写入（编辑器据此提示是否覆盖），
不带 `base` 时照常直接覆盖。这是写入前的一次内容比对，不是原子 CAS；与外部程序
同时写入时仍存在极短竞态。

## 分屏

`+ 分屏` 最多 4 个：2 屏左右均分；3 屏左边一个占满整高、右边上下可拖拽；
4 屏 2×2，横竖分栏都可以拖拽。每个 pane 是独立的终端、WebSocket 和 PTY，
关闭 pane 会回收对应 shell。每个 pane 的悬浮栏里有 🔍，点开后只搜索这个 pane；
`Ctrl+Shift+±` 调整字号。移动端会显示 Esc/Tab/Ctrl/方向键/^C/^D/^L 按键条；
PC 上顶栏变成左侧窄图标栏（44px）；移动端保留顶栏和底部按键条，并预留底部安全区；
触摸设备上文件行的下载/重命名/删除按钮常显；
pane 标题栏改为固定在终端上方（不再悬浮遮挡内容）。

## 标签页

终端区域顶部是标签栏，`＋` 新建标签页，点标签切换，标签右侧 `✕` 关闭。
`＋` 紧跟在最后一个标签后面；宽度放不下时，最旧的标签会折叠到左侧的 `⋯` 下拉菜单，
当前标签始终可见。每个标签页有自己独立的 1–4 个分屏、分栏比例和当前 pane；
切换标签不会断开后台标签页的 WebSocket，也不会丢终端输出。关闭标签页会结束
它包含的所有 shell。

标签列表和每个 pane 的会话 id 保存在 `sessionStorage`：刷新页面后会恢复标签页并
重新接回原来的 shell；服务端进程重启后会话失效，标签页仍在但会得到新 shell。
标签页里的 pane 总数受分屏上限 4 限制；标签页数量不设上限。服务端默认不限制
会话数，只有显式设置 `max_terminals > 0` 时才启用会话上限。

复制/粘贴是终端语义：

- `Ctrl+C`：**有选区时复制，没有选区时发给 shell 作为中断（SIGINT）**；复制后会清掉选区，
  所以下一次 `Ctrl+C` 就是中断。
- `Ctrl+V`、`Shift+Insert`：粘贴，走浏览器原生 paste 事件（xterm 处理
  bracketed paste），不需要申请剪贴板读取权限。
- `Ctrl+Insert`：始终复制。
- 以上只绑定 Ctrl；macOS 的 `Cmd+C` / `Cmd+V` 由 xterm 走浏览器原生 copy/paste 事件，
  前端不再单独判断 `metaKey`。
- PC 左侧图标栏的 `^C` 按钮直接向当前 pane 发送 `0x03`，用于 RDP/远程桌面吞掉 Ctrl、
  或不想用键盘的场景；移动端只在底部按键条保留一个 `^C`，顶栏那个会隐藏。

## 远程 SSH

顶栏的“远程主机”在左侧打开主机列表，内容只有一处来源：服务端用户的
`~/.ssh/config` 里的 `Host`。登录时不会自动打开。

- 侧栏的 `+` 打开“添加连接”弹窗，填主机、用户、端口。保存后自动追加到
  `~/.ssh/config`：

  ```text
  # Added by my-tty
  Host 10.0.0.12
      HostName 10.0.0.12
      User root
      Port 2222
  ```

  同名 Host 已存在时直接报错，不重复写入；文件不存在时新建，已有内容不改动。
- 侧栏顶部的铅笔图标直接在现有文件编辑器里打开 `~/.ssh/config`；保存走编辑器已有的写入流程。
  每行的垃圾桶图标会从 `~/.ssh/config` 删除该 Host（多别名行只删选中的名字）。
- 点击侧栏里的主机打开“连接”弹窗。密码框留空时会自动优先尝试可用的 SSH 私钥 /
  ssh-agent（加密私钥会提示输入口令）；输入密码则优先使用密码认证，无需手动选择认证方式。
- “测试连接”会在进程内完成一次 SSH 握手、主机密钥校验和认证（远程执行 `true`），
  把密码、端口、主机密钥的问题在弹窗里显示出来。“连接”会先做同样的测试，
  只有成功才打开终端；失败时留在弹窗里，不会新建标签页。
- 密码只用于本次测试和连接，不保存，也不进入 URL 或日志。
- 服务端自带 SSH 客户端（`src/ssh/`），不调用系统的 `ssh`，也不依赖 libssh2/OpenSSL：
  - 密钥交换：`curve25519-sha256`；加密：`chacha20-poly1305@openssh.com`；不压缩。
  - 主机密钥：`ssh-ed25519`、`ecdsa-sha2-nistp256`、`rsa-sha2-256` 及对应的
    OpenSSH 主机证书。
  - 用户认证：password、keyboard-interactive（支持多轮提示，OTP/二次验证会逐条弹窗）、
    多因子认证（按服务器的 `AuthenticationMethods` 顺序完成，如 publickey+password）、
    密码过期时设置新密码、ssh-agent、`ssh-ed25519`/`ecdsa-sha2-nistp256`/
    `rsa-sha2-256` 私钥（含 passphrase 加密的 `openssh-key-v1`）以及用户证书。
  - `~/.ssh/config`：`Host`/`Match`（all/host/originalhost/user）、`Include`、`HostName`、
    `User`、`Port`、`IdentityFile`、`CertificateFile`、`IdentitiesOnly`、
    `UserKnownHostsFile`、`GlobalKnownHostsFile`、`StrictHostKeyChecking`、
    `HostKeyAlias`、`ProxyJump`、`ConnectTimeout`、`ServerAliveInterval`、
    `ServerAliveCountMax`。`ProxyCommand`、自定义 `Ciphers`/`KexAlgorithms`/压缩
    会在连接时报错，而不是静默忽略。
  - `known_hosts`：明文与 `|1|` 哈希主机名、`@revoked`、`@cert-authority`。首次连接
    或主机密钥变化时，终端连接会弹窗显示 SHA256 指纹；确认后才继续，新主机接受后
    写回 `known_hosts`。`@revoked` 的密钥任何模式下都拒绝。“测试连接”无法弹窗，
    会提示直接点“连接”去确认指纹。
- 远程会话由服务端的 SSH 连接持有；刷新或断线会接回同一个会话。
  服务端重启后会话失效，终端显示“远程会话已失效”，点击后直接弹出该主机的密码框，
  重连成功会接回原来的标签页，不会新开一个。
- 远程标签页同样支持分屏：“+ 分屏”会在当前标签页里新建本地 shell，可以一个远程分屏配一个本地分屏；
  文件面板跟随当前获得焦点的分屏，在远程与本地文件系统之间自动切换。
- 只支持现代算法矩阵：只提供 `ssh-rsa`/`diffie-hellman-group14-sha1` 的旧服务器
  会被明确拒绝，而不是降级。

## 远程文件

远程终端打开后，文件面板自动切换到该会话的远程文件系统：

- 服务器必须启用 SFTP 子系统（OpenSSH 默认启用）；未启用时会直接报连接失败。
- 远程 shell 的 cwd 通过 SFTP 读取 `/proc/<pid>/cwd` 得到，并驱动文件树；
  不解析终端输出，也不依赖 shell 配置。
- 浏览、读取、编辑、保存、新建、重命名、删除、上传、下载都走同一条 SFTP 通道。
  保存使用临时文件 + `posix-rename@openssh.com` 原子替换；打开后文件被改过会提示冲突。
- 上传和下载沿用本地文件面板的交互与进度条；远程目录暂不提供 tar 打包下载。
- 文件操作绑定在终端会话上：会话结束，对应的远程文件视图一起关闭。

## 会话保持

不需要 tmux/screen：服务端自己维护每个 pane 的 PTY 和环形输出缓冲：初始 64 KiB，按需增长到 512 KiB。

- 刷新页面、网络断开后重新连接，会 attach 回**同一个 shell**，环境变量、
  工作目录、正在运行的程序都还在；服务端只回放客户端没收到的那部分字节。
- WebSocket 每 20 秒有一次应用层心跳。手机锁屏、掉 Wi-Fi、笔记本睡眠造成的
  半开连接会被发现并**自动重连**，不需要手动点状态栏；后台标签页暂停心跳，
  避免浏览器限流造成误判。
- 同一个会话被另一个窗口接管时，旧窗口收到关闭码 4001 并显示“已被其他窗口接管”，
  不会自动重连去抢会话；点状态栏才会重新接回。
- TCP 层开启 keepalive（空闲 60 秒后开始探测，约 2 分钟发现死连接），
  客户端异常下线不会在服务端永久挂着一条连接。
- 回放不会 `reset()` 终端，也不会重建 Terminal，因此滚动位置和文本选择都保留；
  页内重连后可以直接继续复制/粘贴。
- 断开后保留 `--pty-idle-minutes`（默认 30 分钟，0 = 断开即回收）；关掉分屏按钮
  或注销会立即结束对应 shell。
- 会话只在内存里，服务端进程重启后全部失效（重新连接会得到新 shell）。
- 默认不限制同时保留的会话数；显式设置 `max_terminals > 0` 时，超出会优先淘汰已退出、最久没活动的空闲会话。

## 日志

日志写到 **stderr**，由 systemd 收进 journal。每行包含 UTC 时间、级别、组件和
`key=value` 字段，例如：
`2026-12-31T02:58:04.123Z INFO  server: listening version=0.1.9 address=http://127.0.0.1:7387 ...`
只记录关键事件：

- 启动、退出、`accept` 失败；
- 登录成功/失败（只记来源 IP，不记密码）；
- 未认证的 API / WebSocket（路径、来源 IP、请求有没有带 Cookie）；
- 注销；
- WebSocket 连接/断开；
- 会话创建/回收（会话 id 前 8 位与 shell pid）；
- 文件写入、上传、新建目录、重命名、删除（只记路径和字节数）。

不记 HTTP 访问日志，静态资源请求不会产生日志；查询串里的 ticket/session 也不会进日志。
`unauthenticated ...` 这一行用来区分真正的 401 和纯网络失败：只在服务端确实拒绝了请求时出现，
并且按来源 IP 每秒最多记一行，避免匿名请求刷屏。
经本机反向代理访问时，来源 IP 记录为 `127.0.0.1`（不读取 `X-Forwarded-For`）。
注意：应用日志不记查询串，但反向代理自己的 access log 会记录路径和 query（例如
`conn=`、`session=`）；如对此敏感，请在代理层关闭或脱敏 query 日志。

## 安全边界

- 默认只监听 `127.0.0.1`；除登录端点本身外，**所有 `/api/*` 与 WebSocket 都必须携带有效会话**，否则一律 401。
- 密码比较使用定长时间实现。
- HTTP 阶段等待请求头超过 30 秒会被服务端主动断开（防 slowloris）；
  大文件上传/下载与 WebSocket 不受这个计时影响。文件写入/上传另按
  “32 KiB/s + 2 分钟”给整个请求一个上限，慢速 body 不能长期占住连接和临时文件。
- 带 `Origin` 的 WebSocket 请求必须与 `Host` 一致；一次性票据用一次即失效，
  即使同时带了 Cookie 也会优先消费票据。
- 所有非 GET/HEAD 请求带 `Origin` 时，也必须与 `Host` / 受信任的
  `X-Forwarded-Host` 一致，否则 403。反向代理需要保留原始 `Host`，或者设置
  `X-Forwarded-Host`，否则写操作会被拒绝。
- 请求体没有完整读取的错误响应会直接关闭连接，避免残余 body 被当成下一个请求。
- `X-Forwarded-Host` / `X-Forwarded-Proto` 只在对端是回环地址（本机反向代理）时信任；
  直连客户端伪造这两个头不会改变 Origin 校验或 Cookie 的 `Secure` 属性。
- 静态资源/未知路径不接受请求体；未登录的 API 请求不会为了 keep-alive 去读取
  可能永远发不完的 body。
- `SIGTERM`/`SIGINT` 会停止 accept、回收所有 PTY 后退出。
- 默认不限制会话数；只有 `max_terminals > 0` 时才启用上限。分屏上限 4。
- 登录失败限速、账户锁定和失败退避不是本项目功能。单进程只负责密码校验；
  爆破防护交给反向代理、防火墙或 fail2ban。这是已接受的非目标，不再作为
  安全审计问题提出。

TLS 不属于本项目：请让进程只监听回环地址，把明文 HTTP/WS 交给外部反向代理。
本项目不包含证书、TLS 代码或反向代理配置文件。

## 前端依赖

`web/vendor/xterm/` 内是 `@xterm/xterm@6.0.0`、
`@xterm/addon-search@0.16.0`、`@xterm/addon-web-links@0.12.0` 的构建产物
（MIT，许可证同目录）。xterm 6 默认就是 DOM renderer，因此文本可以用浏览器
原生方式选择与复制；没有引入 WebGL/Canvas addon。

前端对 xterm 6.0 做了一处输入修补：Safari 和部分输入法（如中文输入法的英文模式）
会让字符的 `input` 事件早于它自己的 `keydown`，xterm 用 `_keyDownSeen` 去重时会把
字符当成重复事件丢掉；而移动端浏览器又会在 `keydown` 已经发出字符后补发一次
composed `insertText`，无条件清标记会让字符变成两个（`ls` → `llss`）。

现在的规则是：触摸设备（`pointer: coarse`）上可打印字符只走浏览器的 `input` 路径，
不再让 xterm 在 keydown/keypress 里先发一次；桌面细指针仍走原来的键盘路径。另外只在
`keydown` 没有对应字符（229/Process、组合输入、带 Ctrl/Alt/Meta）时才清掉
`_keyDownSeen`，普通按键继续由 xterm 去重。桌面 Chrome/Safari 的正常按键不会产生
`input` 事件，行为不变。

排查输入问题可以在 URL 加 `?debug-input=1`，页面会在控制台打印
`keydown`/`keypress`/`beforeinput`/`input` 的原始字段。

`web/vendor/fonts/` 内置 JetBrains Mono v2.304（OFL 1.1）、JetBrainsMono
Nerd Font Mono 和 JuliaMono。DOM 渲染器只能靠字体绘制方框/方块字符；
JetBrains Mono 没有的图标和标准符号分别由后两个字体补。主字体在创建终端前加载，
两个回退字体异步加载，TUI 的边框、色块和图标才能连续且不被右边裁掉。

## 验证

```sh
zig test src/tests.zig        # 配置、认证/会话、PTY 环境、协议、文件边界
./scripts/smoke.sh            # 真实进程：认证、文件/上传/归档、WS+PTY、优雅退出
./scripts/browser-test.sh     # 浏览器回归（先 npm --prefix tests/browser ci 并装 chromium）
./scripts/build-release.sh    # ReleaseSafe + strip，约 3.9 MiB
```

CI 在 `.github/workflows/ci.yml`：格式检查、构建、单测、smoke，以及独立的浏览器任务。

## 许可证

本项目以 MIT 许可证发布，见 [LICENSE](LICENSE)。二进制内嵌的 xterm.js（MIT）、
JetBrains Mono（OFL 1.1）、JetBrainsMono Nerd Font Mono 和 JuliaMono 许可见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)，
发布包的 `licenses/` 目录里也带完整文本。
