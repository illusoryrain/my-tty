# my-tty

[简体中文](README.md)

A single-binary web terminal: Zig serves HTTP/WebSocket and drives a Linux PTY or
Windows ConPTY; the browser renders the terminal with xterm.js's **DOM renderer**.
Static assets are embedded at build time, so there is no Node/npm at runtime. The
UI supports Chinese and English (browser language, or `?lang=en` / `?lang=zh`).

Status:

| Feature | Status |
|---|---|
| Login (modal / 7-day session / idle timeout / logout) | ✅ |
| Connection limit, Origin checks, graceful shutdown | ✅ |
| WebSocket ⇄ PTY, real shell (Linux PTY / Windows ConPTY) | ✅ |
| Built-in session persistence (refresh/automatic reconnect to the same shell, incremental replay) | ✅ |
| Multiple tabs, each with independent 1–4 panes and draggable splitters | ✅ |
| Font size adjustment | ✅ |
| Remote SSH: list hosts from `~/.ssh/config`, add and connect in a dialog (built-in client, no system `ssh`) | ✅ |
| Terminal search / links / mobile key bar | ✅ |
| File manager, text editor, single-PUT upload / download / directory tar | ✅ |
| Config file / environment / command-line precedence | ✅ |

## Build and run

```sh
zig build                    # Debug: debug info, large; local debugging only
zig test src/tests.zig
./zig-out/bin/my-tty --port 7387 --password 'my-tty-please-change-this'
# open http://127.0.0.1:7387/ and enter the password in the dialog

./scripts/build-release.sh                # release: ReleaseSafe + strip, ~3.9 MiB
./scripts/build-release.sh aarch64-linux  # cross-compile for ARM64
zig build -Dtarget=x86_64-windows -Doptimize=safe  # Windows x64 (ConPTY)
zig build -Dtarget=aarch64-windows -Doptimize=safe # Windows ARM64 (ConPTY)
```

`build-release.sh` is equivalent to `zig build -Doptimize=safe -Dstrip=true` and
takes an optional Zig target (`aarch64-linux`, `arm-linux-musleabihf`, ...), so
the host `strip` does not need to understand the target format. Deploy the
stripped binary; do not install the Debug build (tens of MiB).

Official releases are built by GitHub Actions on `v*` tags: static x86_64 and
aarch64 Linux binaries (each compiled on a native runner of that architecture
and launched once with `--check-config`) plus `windows-x86_64` and
`windows-aarch64` zips (cross-compiled on the Ubuntu runner), then published
automatically. CI passes an explicit `-Dtarget` so the binaries use the
architecture's baseline CPU, not the runner's instruction set. There is no
32-bit ARM runner; use the cross-compile target above if you need one.

Frontend assets are embedded at compile time, pre-compressed to gzip at startup
(about 730 KiB -> 218 KiB overall; the font is already compressed), and tagged with a per-process ETag.
References to the entry script, stylesheets, and the font inside the page carry a
content hash (`/app.js?v=…`); those URLs are cached for a year as `immutable`, so
opening the page no longer revalidates every file, and any content change changes
the URL. Frontend JS is native ES modules: the module graph shares one content
version and relative imports are rewritten to `./xxx.js?v=…`, so reloads no
longer revalidate every module. The page itself and unversioned URLs still
revalidate with `no-cache`, get a 304 on a hit, and automatically pick up new
files after a restart. JSON API responses above 1 KiB are gzipped on demand as
well (big directory listings and text file reads benefit most) and fall back to
plain text when the client does not accept it.

If `--password` is omitted, a random password is generated and printed to the
terminal; it changes on restart.

Choose a shell:

```sh
./zig-out/bin/my-tty --shell /bin/zsh --password 'my-tty-please-change-this'
```

The shell inside the terminal is a **login shell**: its home directory and identity
come from the running user's `/etc/passwd`, not just `$HOME`. That means startup via
systemd, `rc.local`, or cron (where `HOME` may be missing) and `sudo`/`su` (where a
foreign `HOME` may linger) still start in the correct home directory. Like an SSH
login it loads `/etc/profile`, `~/.profile` (or the zsh equivalents), and
`/etc/environment`, so `PATH`, `EDITOR`, and similar variables are present;
`--shell` is also exported as `$SHELL`. An explicitly set, accessible `$HOME` still
takes precedence, which keeps temporary directories and tests working.

## Configuration

Precedence: **defaults < config file < environment < command line**.
Reads `./my-tty.json` by default (skipped if missing).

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

Environment variables: `MYTTY_CONFIG`, `MYTTY_HOST`, `MYTTY_PORT`, `MYTTY_SHELL`,
`MYTTY_PASSWORD`, `MYTTY_SESSION_TTL_DAYS`, `MYTTY_SESSION_IDLE_HOURS`,
`MYTTY_MAX_TCP_CONNECTIONS`, `MYTTY_MAX_TERMINALS`, `MYTTY_PTY_IDLE_MINUTES`.
`max_tcp_connections` limits concurrent TCP connections (HTTP + WebSocket);
`max_terminals` limits concurrently live terminals (PTY/shell). Both default to
`0` (unlimited): the deployment layer (ulimit, cgroups, reverse proxy, memory)
decides how many are allowed. Set a positive value only when you want an
explicit hard cap; the application imposes no 64/16-style default. The old
`max_connections` / `max_sessions` keys, `MYTTY_MAX_CONNECTIONS` /
`MYTTY_MAX_SESSIONS` variables, and `--max-connections` / `--max-sessions`
flags remain accepted as compatibility aliases.
See `my-tty --help` for all options; the repo includes `my-tty.example.json`.
`my-tty --check-config` validates the config and exits without starting the server.

## Verify a release

Download the archive for your architecture plus `SHA256SUMS` from GitHub Releases
(Linux: `my-tty-<version>-<arch>-linux.tar.gz`; Windows:
`my-tty-<version>-windows-<arch>.zip`, where `arch` is `x86_64` or `aarch64`),
then verify before extracting:

```sh
sha256sum -c SHA256SUMS --ignore-missing
tar -xzf my-tty-<version>-<arch>-linux.tar.gz   # Linux
unzip my-tty-<version>-windows-<arch>.zip       # Windows
```

`my-tty --version` must match the release tag.

## As a systemd service

The repo ships `deploy/my-tty.service`. It is a plain systemd unit: the single
binary runs directly; no Docker, no container, no runtime dependencies.

The unit's `User=my-tty`, `Group=my-tty`, and `WorkingDirectory=/srv/work`
require that user, group, and directory to exist. Create them before enabling
the service:

```sh
./scripts/build-release.sh              # build ReleaseSafe + strip first
sudo install -Dm755 zig-out/bin/my-tty /usr/local/bin/my-tty
sudo useradd --system --user-group --create-home --home-dir /srv/work --shell /bin/bash my-tty
sudo install -d -o my-tty -g my-tty -m 750 /srv/work
sudo install -d -o root -g my-tty -m 750 /etc/my-tty
sudo install -m640 -o root -g my-tty my-tty.example.json /etc/my-tty/my-tty.json
sudoedit /etc/my-tty/my-tty.json        # at least change password / shell
sudo install -Dm644 deploy/my-tty.service /etc/systemd/system/my-tty.service
sudo systemctl daemon-reload
sudo systemctl enable --now my-tty
journalctl -u my-tty -f
```

- Keep the password in `/etc/my-tty/my-tty.json` (`0640 root:my-tty`), never in
  `ExecStart`, where it would appear in `ps` and the journal.
- The service runs as the dedicated `my-tty` user with home `/srv/work`;
  everything the terminal can do is bounded by that user. `WorkingDirectory`
  is only the process cwd; the shell starts in the home directory from
  `/etc/passwd` for that user (not from `$HOME`), and the file panel starts at `/`.
- `--check-config` runs before startup; a bad config fails the service instead
  of running with it.
- Listens on `127.0.0.1` by default; for remote access use an SSH tunnel or an
  external reverse proxy. TLS is out of scope.
- On stop, `KillMode=mixed` sends SIGTERM only to the main process, which reaps
  all PTYs itself.

### Running as root (optional)

If the machine is yours alone and you want the terminal to be root directly
(no sudo), you can skip the dedicated user:

```sh
sudo install -d -m 700 /etc/my-tty
sudo install -m 600 my-tty.example.json /etc/my-tty/my-tty.json
sudoedit /etc/my-tty/my-tty.json        # at least change password / shell
```

Change `User=my-tty` to `User=root` in the unit and remove `Group=` and
`WorkingDirectory=` (or make sure `/srv/work` exists):

```ini
[Service]
Type=simple
User=root
ExecStartPre=/usr/local/bin/my-tty --config /etc/my-tty/my-tty.json --check-config
ExecStart=/usr/local/bin/my-tty --config /etc/my-tty/my-tty.json
```

The PTY and file API then run as root, equivalent to logging in over SSH as
root. Do not keep `User=my-tty` without creating that user, and do not enable
`ProtectSystem`/`PrivateTmp`-style sandboxing in root mode, since it would
restrict normal terminal work.

## Authentication

- A login dialog appears first; until you log in, terminals, the file API, and
  WebSockets are all rejected.
- The password lives only in the server config; the browser gets a random
  session cookie: `HttpOnly; SameSite=Strict; Path=/`, with `Secure` added
  automatically when a reverse proxy terminates HTTPS.
- Sessions last **7 days** by default (`--session-ttl-days`, 1–365); the idle
  timeout defaults to 24 hours (`--session-idle-hours`, 0 disables it). While the
  page is open it re-checks `/api/auth/status` every 5 minutes to keep the
  session alive: terminal keystrokes travel over the WebSocket and do not count
  as HTTP requests, so without this heartbeat a page left open without reloading
  would eventually hit the idle timeout.
- A transient network failure (phone just unlocked, Wi-Fi reassociating) no
  longer shows the password dialog: the page retries quietly and enters on its
  own once the network is back. Only an explicit 401 from the server asks for the
  password again.
- "Logout" (left icon rail on desktop / top bar on mobile) clears both the
  server-side session and the cookie; all terminals close.
- Sessions are in-memory: after a server restart you must log in again.
  One-time WS tickets expire after 30 seconds. Terminal sessions are in-memory
  too; shells do not survive a server restart.
- Concurrent connections are unlimited by default; set `max_tcp_connections > 0`
  to opt into an explicit cap.

## File manager and editor

The left "Files" panel starts at `/` and can browse the whole filesystem. Drag
the splitter to resize it; double-click the splitter to restore the default
width. The setting is stored in the browser. Directories are shown as a tree:
click a directory name to select and expand it, click the triangle to
collapse/expand. Only the rows near the viewport are rendered, so directories
with thousands of entries stay smooth. New files and uploads go to the currently selected directory;
the breadcrumb at the top jumps directly to any level. When you `cd` in the
terminal or run `pwd`, the panel follows the shell's cwd.
The directory-follow toggle next to Refresh is on by default; turn it off and
the tree stops following the terminal, turn it back on and it realigns
immediately. The state is stored in the browser.
Supports creating files/directories, rename, recursive delete, upload/download,
and plain-text editing (≤1 MiB, `Ctrl+S` to save). New file/directory/rename use
an in-page dialog rather than the native `prompt`.
Upload by clicking ⇪, dragging into the panel, or dropping onto a directory row;
files are sent with a single PUT, with progress and cancel. The single-file limit
is 64 MiB. An interrupted upload must be retried; there is no resume support.
In-progress upload temp files are `0600`. When overwriting an existing file, its
original mode/owner/xattrs are restored after the write. New files follow the
process umask: the provided systemd unit uses `0077`, so they are `0600` by
default; with `0022` they are usually `0644`.
Downloads stream with `Content-Disposition: attachment`; directories download as
`.tar`.
A single listing returns at most 10,000 entries (the UI notes truncation);
directory archives cap at 50,000 entries / 8 GiB, then stop and write
`MY-TTY-TRUNCATED.txt` instead of producing a corrupt tar.
All path parameters are relative to `/`; absolute paths and `..` are rejected;
symlinks are not restricted.
HTTP API: `GET /api/fs/list|read|download`, `PUT /api/fs/write|upload`,
`POST /api/fs/mkdir|rename`, `DELETE /api/fs/delete`.
`read` returns a content hash `version`; when `write` is given `base=<version>`
and the file has been changed or deleted in the meantime, it answers
`409 {"error":"modified_on_disk"}` without writing (the editor then asks whether
to overwrite). Without `base` it overwrites as before. The check compares the
content immediately before the write; it is not an atomic CAS, so an external
writer racing the same instant can still be overwritten.

## Panes

`+ Pane` adds up to 4: with 2 panes the width is split evenly; with 3 the left
pane spans the full height and the right side is split vertically with a
draggable splitter; with 4 it is a 2×2 grid, both splitters draggable. Each pane
has its own terminal, WebSocket, and PTY; closing a pane reaps its shell.
Each pane's floating bar has a 🔍 that opens search for that pane only;
`Ctrl+Shift+±` adjusts font size. On mobile an Esc/Tab/Ctrl/arrow/^C/^D/^L key
bar is shown; on desktop the
top bar becomes a narrow 44px icon rail on the left; mobile keeps the top bar
and the bottom key bar and reserves the bottom safe area. On touch devices,
download/rename/delete buttons on file rows are always visible. Pane headers are
fixed above the terminal instead of floating over the content.

## Tabs

The tab bar sits at the top of the terminal area. `＋` adds a tab, click
a tab to switch, `✕` on the right closes it. `＋` follows the last tab; when the
width runs out, the oldest tabs collapse into a `⋯` menu on the left, while the
active tab stays visible. Each tab has its own 1–4 panes, split ratios, and
active pane; switching tabs does not disconnect background tabs' WebSockets or
lose output. Closing a tab ends all shells it contains.

The tab list and each pane's session id are kept in `sessionStorage`: reloading
restores the tabs and reattaches to the same shells. After a server restart the
tabs remain but get new shells. Panes per tab are capped at 4; tab count is not
capped. The server does not limit session count by default; `max_terminals > 0`
opts into a cap.

Copy/paste follows terminal semantics:

- `Ctrl+C`: copies when there is a selection, otherwise sends SIGINT to the
  shell. Copying clears the selection, so the next `Ctrl+C` interrupts.
- `Ctrl+V`, `Shift+Insert`: paste via the browser's native paste
  event (xterm handles bracketed paste); no clipboard read permission needed.
- `Ctrl+Insert`: always copies.
- Only Ctrl is bound; on macOS, `Cmd+C`/`Cmd+V` go through xterm's native
  copy/paste events and the frontend no longer checks `metaKey`.
- The `^C` button on the desktop icon rail sends `0x03` to the active pane, for
  RDP/remote-desktop setups that swallow Ctrl or when you do not want the
  keyboard. On mobile only the bottom key bar keeps a `^C`; the top-bar one is
  hidden.

## Remote SSH

The **Remote hosts** button opens the host list in the left sidebar. Its only
source is the service user's `~/.ssh/config`, and it does not open on login.

- The `+` button opens an **Add connection** popup with host, user and port.
  Saving appends to `~/.ssh/config`:

  ```text
  # Added by my-tty
  Host 10.0.0.12
      HostName 10.0.0.12
      User root
      Port 2222
  ```

  A duplicate Host name is an error and nothing is written. If the file is
  missing it is created; existing contents are never rewritten.
- The pencil button in the sidebar header opens `~/.ssh/config` in the existing
  file editor; saving uses the editor's normal write path. The trash icon on a
  row deletes that Host block (for a multi-alias Host line, only the selected
  alias is removed).
- Clicking a host opens a **Connect** popup. Leave the password blank to try an
  available SSH private key / ssh-agent first (an encrypted key prompts for its
  passphrase); enter a password to prefer password auth. No manual auth-mode
  selection is needed.
- **Test connection** performs a full SSH handshake, host-key check and
  authentication in-process (runs `true` remotely) and reports password, port or
  host-key problems in the popup. **Connect** runs the same test first and only
  opens a terminal when it succeeds; failures stay in the popup and never create
  a tab.
- The password is used only for that test and connection; it is not saved and
  never appears in a URL or log.
- The server ships its own SSH client (`src/ssh/`); it does not invoke the system
  `ssh` and does not depend on libssh2/OpenSSL:
  - KEX `curve25519-sha256`; cipher `chacha20-poly1305@openssh.com`; no compression.
  - Host keys `ssh-ed25519`, `ecdsa-sha2-nistp256`, `rsa-sha2-256` and their
    OpenSSH host certificates.
  - Auth: password, keyboard-interactive with multi-round prompts (OTP/2FA gets
    one dialog per prompt), multi-factor in the server's `AuthenticationMethods`
    order (e.g. publickey+password), expired-password change, ssh-agent,
    `ssh-ed25519` / `ecdsa-sha2-nistp256` / `rsa-sha2-256` keys (including
    passphrase-protected `openssh-key-v1`) and user certificates.
  - `~/.ssh/config`: `Host`/`Match` (all/host/originalhost/user), `Include`,
    `HostName`, `User`, `Port`, `IdentityFile`, `CertificateFile`,
    `IdentitiesOnly`, `UserKnownHostsFile`, `GlobalKnownHostsFile`,
    `StrictHostKeyChecking`, `HostKeyAlias`, `ProxyJump`, `ConnectTimeout`,
    `ServerAliveInterval`, `ServerAliveCountMax`. `ProxyCommand` and custom
    `Ciphers`/`KexAlgorithms`/compression are rejected at connect time instead of
    being silently ignored.
  - `known_hosts`: plain and `|1|` hashed names, `@revoked`, `@cert-authority`.
    On a first connection or a changed host key, the terminal connection shows the
    SHA256 fingerprint and waits for confirmation; accepted new hosts are written
    back. Keys marked `@revoked` are rejected in every mode. **Test connection**
    cannot prompt, so it tells you to press **Connect** and confirm the fingerprint.
- Remote sessions are held by the server-side SSH connection; refresh or reconnect
  attaches to the same session. After a server restart the session is gone, the
  pane shows "remote session expired"; clicking it opens that host's password
  popup, and a successful reconnect reuses the existing tab.
- Remote tabs support splitting too: **+ Split** adds a local shell pane to the
  same tab, so a remote pane and a local pane can sit side by side. The file
  panel follows the focused pane and switches between remote and local sources.
- Only the modern algorithm matrix is supported: servers that only offer
  `ssh-rsa` / `diffie-hellman-group14-sha1` are rejected with a clear error
  rather than downgraded.

## Remote files

Once a remote terminal is open, the file panel switches to that session's remote
filesystem:

- The server must enable the SFTP subsystem (OpenSSH does by default); otherwise
  the connection fails with an explicit error.
- The remote shell cwd is read from `/proc/<pid>/cwd` over SFTP and drives the
  tree; terminal output is not parsed and no shell integration is required.
- Browsing, reading, editing, saving, creating, renaming, deleting, uploading and
  downloading all use the same SFTP channel. Saves stage a temp file and replace
  via `posix-rename@openssh.com`; edits made after opening are reported as a
  conflict.
- Upload and download reuse the local panel's interaction and progress UI;
  tar download of a remote directory is not offered.
- File operations are bound to the terminal session: when it ends, the remote
  file view closes with it.

## Session persistence

No tmux/screen needed: the server keeps each pane's PTY and a ring buffer that
starts at 64 KiB and grows to 512 KiB as output accumulates.

- Reloading the page or reconnecting after a network drop attaches back to the
  **same shell**; environment variables, cwd, and running programs are
  preserved. The server replays only the bytes the client missed.
- The WebSocket carries an application-level heartbeat every 20 seconds. Half-open
  connections caused by a locked phone, a Wi-Fi drop, or a sleeping laptop are
  detected and **reconnected automatically**, with no need to click the status
  bar. Background tabs pause the heartbeat so browser throttling is not mistaken
  for a dead connection.
- When another window takes over the same session, the old window receives close
  code 4001 and shows "taken over by another window"; it does not auto-reconnect
  and fight for the session. Click the status bar to take it back.
- TCP keepalive is enabled (probe after 60 seconds idle, dead peer detected in
  about 2 minutes), so a client that disappears without a FIN does not leave a
  connection hanging on the server forever.
- Replay never calls `reset()` or recreates the Terminal, so scroll position and
  text selection survive; copy/paste keeps working after an in-page reconnect.
- After a disconnect the shell is kept for `--pty-idle-minutes` (default 30,
  0 = reap immediately); closing the pane button or logging out ends the shell
  immediately.
- Sessions are memory-only; a server restart drops them all (reconnecting gets a
  new shell).
- Sessions are not limited by default; with `max_terminals > 0`, exited and
  least-recently-active idle sessions are evicted first when the cap is hit.

## Logs

Logs go to **stderr** and land in the journal under systemd. Each line has a UTC
timestamp, level, component and `key=value` fields, for example:
`2026-12-31T02:58:04.123Z INFO  server: listening version=0.1.9 address=http://127.0.0.1:7387 ...`
Only key events are logged:

- startup, exit, `accept` failures;
- login success/failure (source IP only, never the password);
- unauthenticated API/WebSocket requests (path, source IP, whether a cookie was
  sent);
- logout;
- WebSocket connect/disconnect;
- session create/reap (first 8 chars of the session id and the shell pid);
- file write, upload, mkdir, rename, delete (path and byte count only).

No HTTP access log; static asset requests produce nothing, and tickets/sessions
in query strings never reach the log. The "unauthenticated" line distinguishes a
real 401 from a plain network failure: it only appears when the server actually
rejected the request, and it is limited to one line per source IP per second so
anonymous requests cannot flood the journal. Behind a local reverse proxy the
source IP is logged as `127.0.0.1` (`X-Forwarded-For` is not read). The
application does not log query strings, but the reverse proxy's own access log
will record paths and query strings (`conn=`, `session=`, ...); disable or
redact query logging there if that matters.

## Security model

- Listens on `127.0.0.1` by default; except for the login endpoint, **every
  `/api/*` and WebSocket requires a valid session**, otherwise 401.
- Constant-time password comparison.
- Request headers that take longer than 30 seconds are closed by the server
  (slowloris); large uploads/downloads and WebSockets are exempt. File writes and
  uploads get an overall limit of "32 KiB/s + 2 minutes", so a trickling body
  cannot pin a connection and a temp file forever.
- WebSocket requests with an `Origin` must match `Host`; one-time tickets are
  consumed on use, even when a cookie is also present.
- All non-GET/HEAD requests with an `Origin` must match `Host` / a trusted
  `X-Forwarded-Host`, otherwise 403. A reverse proxy must preserve the original
  `Host` or set `X-Forwarded-Host`, or writes will be rejected.
- Responses for requests whose body was not fully read close the connection, so
  leftover body bytes cannot be parsed as the next request.
- `X-Forwarded-Host` / `X-Forwarded-Proto` are trusted only when the peer is
  loopback (a local reverse proxy); a direct client forging them cannot change
  Origin checks or the cookie's `Secure` flag.
- Static assets/unknown paths do not accept request bodies; unauthenticated API
  requests do not drain a body just to keep the connection alive.
- `SIGTERM`/`SIGINT` stop accept, reap all PTYs, then exit.
- Sessions are unlimited by default; `max_terminals > 0` enables a cap. Panes are capped at 4.
- Login-failure throttling, account lockout, and backoff are explicit non-goals.
  The process only verifies the password; brute-force protection belongs to a
  reverse proxy, firewall, or fail2ban. Do not raise this as a security-audit
  finding.

TLS is out of scope: bind to loopback and terminate plaintext HTTP/WS at an
external reverse proxy. This project contains no certificates, TLS code, or
reverse-proxy config.

## Frontend dependencies

`web/vendor/xterm/` contains build artifacts of `@xterm/xterm@6.0.0`,
`@xterm/addon-search@0.16.0`, and
`@xterm/addon-web-links@0.12.0` (MIT, licenses alongside). xterm 6 uses the DOM
renderer by default, so text can be selected/copied natively; no WebGL/Canvas
addon is included.

The frontend patches one xterm 6.0 input issue: Safari and some IMEs (e.g., the
English mode of a Chinese IME) deliver a character's `input` event before its
`keydown`; xterm's `_keyDownSeen` dedup then drops the character as a duplicate.
Mobile browsers also send an extra composed `insertText` after keydown already
emitted the character, and clearing the flag unconditionally doubles characters
(`ls` → `llss`).

Current rule: on touch devices (`pointer: coarse`), printable characters go only
through the browser `input` path, never through xterm's keydown/keypress first;
desktop fine pointers keep the original keyboard path. `_keyDownSeen` is cleared
only when keydown produced no character (229/Process, composition,
Ctrl/Alt/Meta); normal keys stay deduped by xterm. Normal desktop Chrome/Safari
typing emits no `input` events, so behavior is unchanged.

To debug input, add `?debug-input=1` to the URL; the page logs raw
`keydown`/`keypress`/`beforeinput`/`input` fields.

`web/vendor/fonts/` bundles JetBrains Mono v2.304 (OFL 1.1), JetBrainsMono
Nerd Font Mono and JuliaMono. The DOM renderer draws box/block characters
with the font; icons and standard symbols missing from JetBrains Mono come from
the other two. The primary font loads before the terminal is created; the two
fallbacks load asynchronously, keeping TUI borders, blocks and icons continuous
and unclipped.

## Verification

```sh
zig test src/tests.zig        # config, auth/sessions, PTY env, protocol, file paths
./scripts/smoke.sh            # real process: auth, files/upload/archive, WS+PTY, graceful shutdown
./scripts/browser-test.sh     # browser regression (npm --prefix tests/browser ci + chromium first)
./scripts/build-release.sh    # ReleaseSafe + strip, ~3.9 MiB
```

CI lives in `.github/workflows/ci.yml`: format check, build, unit tests, smoke,
and a separate browser job.

## License

Released under the MIT License; see [LICENSE](LICENSE). The embedded xterm.js
(MIT), JetBrains Mono (OFL 1.1), JetBrainsMono Nerd Font Mono and
JuliaMono notices are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md); release archives also ship the
full texts in their `licenses/` directory.
