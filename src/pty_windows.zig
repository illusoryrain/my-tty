//! Windows ConPTY 终端与双向管道实现。
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = std.Io.Dir;
const win = @import("platform/win.zig");
const Waker = @import("platform/waker.zig").Waker;

const conpty_version = "1.25.261109001";
const conpty_dll_bytes = switch (builtin.cpu.arch) {
    .x86_64 => @embedFile("win_conpty/x64/conpty.dll"),
    .aarch64 => @embedFile("win_conpty/arm64/conpty.dll"),
    else => @compileError("bundled ConPTY supports x86_64 and arm64 Windows"),
};
const openconsole_bytes = switch (builtin.cpu.arch) {
    .x86_64 => @embedFile("win_conpty/x64/OpenConsole.exe"),
    .aarch64 => @embedFile("win_conpty/arm64/OpenConsole.exe"),
    else => @compileError("bundled ConPTY supports x86_64 and arm64 Windows"),
};

const CreatePseudoConsoleFn = *const fn (size: win.COORD, hInput: win.HANDLE, hOutput: win.HANDLE, dwFlags: win.DWORD, phPC: *win.HPCON) callconv(.winapi) win.HRESULT;
const ResizePseudoConsoleFn = *const fn (hPC: win.HPCON, size: win.COORD) callconv(.winapi) win.HRESULT;
const ClosePseudoConsoleFn = *const fn (hPC: win.HPCON) callconv(.winapi) void;

var conpty_mutex: Io.Mutex = .init;
var conpty_loaded = false;
var conpty_create: ?CreatePseudoConsoleFn = null;
var conpty_resize: ?ResizePseudoConsoleFn = null;
var conpty_close: ?ClosePseudoConsoleFn = null;

fn installFile(io: Io, gpa: std.mem.Allocator, dir: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(gpa, &.{ dir, name });
    defer gpa.free(path);
    const replace = if (Dir.cwd().statFile(io, path, .{})) |_| blk: {
        const existing = Dir.cwd().readFileAlloc(io, path, gpa, .limited(bytes.len)) catch break :blk true;
        defer gpa.free(existing);
        if (std.mem.eql(u8, existing, bytes)) return;
        break :blk true;
    } else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    var atomic = try Dir.cwd().createFileAtomic(io, path, .{ .replace = replace });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    if (replace) {
        try atomic.replace(io);
    } else {
        atomic.link(io) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

fn ensureConpty(io: Io, gpa: std.mem.Allocator) !void {
    conpty_mutex.lockUncancelable(io);
    defer conpty_mutex.unlock(io);
    if (conpty_loaded) return;

    var local_buf: [std.fs.max_path_bytes]u16 = undefined;
    const local_w = envVar("LOCALAPPDATA", &local_buf) orelse envVar("TEMP", &local_buf) orelse
        return error.NoConptyDirectory;
    const local = try std.unicode.wtf16LeToWtf8Alloc(gpa, local_w);
    defer gpa.free(local);
    const arch_name = switch (builtin.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => "unknown",
    };
    const dir_name = try std.fmt.allocPrint(gpa, "conpty-{s}-{s}", .{ conpty_version, arch_name });
    defer gpa.free(dir_name);
    const dir = try std.fs.path.join(gpa, &.{ local, "my-tty", dir_name });
    defer gpa.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    try installFile(io, gpa, dir, "conpty.dll", conpty_dll_bytes);
    try installFile(io, gpa, dir, "OpenConsole.exe", openconsole_bytes);

    const dll_path = try std.fs.path.join(gpa, &.{ dir, "conpty.dll" });
    defer gpa.free(dll_path);
    const dll_w = try std.unicode.utf8ToUtf16LeAllocZ(gpa, dll_path);
    defer gpa.free(dll_w);
    const module = win.LoadLibraryExW(dll_w.ptr, null, 0) orelse return error.ConptyLoadFailed;
    const proc_create = win.GetProcAddress(module, "ConptyCreatePseudoConsole") orelse return error.ConptyLoadFailed;
    const proc_resize = win.GetProcAddress(module, "ConptyResizePseudoConsole") orelse return error.ConptyLoadFailed;
    const proc_close = win.GetProcAddress(module, "ConptyClosePseudoConsole") orelse return error.ConptyLoadFailed;
    conpty_create = @ptrCast(@alignCast(proc_create));
    conpty_resize = @ptrCast(@alignCast(proc_resize));
    conpty_close = @ptrCast(@alignCast(proc_close));
    conpty_loaded = true;
}

pub const ProcessId = i64;

pub const Handle = struct {
    kind: enum { invalid, conpty, pair } = .invalid,
    read: win.HANDLE = win.INVALID_HANDLE_VALUE,
    write: win.HANDLE = win.INVALID_HANDLE_VALUE,
    hpc: ?win.HPCON = null,
    process: ?win.HANDLE = null,
    job: ?win.HANDLE = null,
    pid: u32 = 0,
    powershell: bool = false,
};

pub const invalid_handle: Handle = .{};

pub const Pty = struct {
    master: Handle,
    child: ProcessId,
};

/// 远程会话使用的双向本地管道对：session 端交给会话层，conn 端交给 SSH owner。
pub const Duplex = struct {
    session: Handle,
    conn: Handle,
};

pub const SpawnError = error{
    OpenPtyFailed,
    ForkFailed,
    EmptyArgv,
    SystemResources,
    InvalidUtf8,
} || std.mem.Allocator.Error;

pub const EnvVar = struct {
    key: []const u8,
    value: []const u8,
};

pub const SpawnOptions = struct {
    shell: []const u8,
    argv: ?[]const []const u8 = null,
    extra_env: ?[]const EnvVar = null,
    environ: std.process.Environ,
    cols: u16 = 80,
    rows: u16 = 24,
};

pub const WaitResult = enum { handle, wake, timeout };

fn pipePair(read_handle: *win.HANDLE, write_handle: *win.HANDLE) !void {
    if (!win.CreatePipe(read_handle, write_handle, null, 0).toBool())
        return error.SystemResources;
}

fn quoteArg(alloc: std.mem.Allocator, arg: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
        } else if (c == '"') {
            try out.appendNTimes(alloc, '\\', backslashes * 2 + 1);
            try out.append(alloc, '"');
            backslashes = 0;
        } else {
            try out.appendNTimes(alloc, '\\', backslashes);
            backslashes = 0;
            try out.append(alloc, c);
        }
    }
    try out.appendNTimes(alloc, '\\', backslashes * 2);
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

fn isPowerShellShell(shell: []const u8) bool {
    const slash = std.mem.lastIndexOfAny(u8, shell, "\\/") orelse return false;
    const base = shell[slash + 1 ..];
    return std.ascii.eqlIgnoreCase(base, "powershell.exe") or
        std.ascii.eqlIgnoreCase(base, "powershell") or
        std.ascii.eqlIgnoreCase(base, "pwsh.exe") or
        std.ascii.eqlIgnoreCase(base, "pwsh");
}

/// 注入到 PowerShell 的初始命令：保留用户原始 prompt，只在每次 prompt 时把
/// 真实文件系统位置写进 sidecar 文件。PowerShell 的 Set-Location 不会更新
/// 进程 PEB CurrentDirectory，不能像 cmd 那样直接读 PEB。
const powershell_init =
    \\$global:__mytty_orig_prompt = $function:prompt;
    \\function global:prompt {
    \\  try {
    \\    $p = $executionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath;
    \\    if ($p) {
    \\      $d = Join-Path $env:USERPROFILE '.cache\my-tty';
    \\      [IO.Directory]::CreateDirectory($d) | Out-Null;
    \\      [IO.File]::WriteAllText((Join-Path $d ('cwd-' + $PID + '.txt')), $p);
    \\    }
    \\  } catch {}
    \\  if ($global:__mytty_orig_prompt) { & $global:__mytty_orig_prompt } else { "PS $p> " }
    \\}
;

fn buildPowerShellCommand(alloc: std.mem.Allocator, shell: []const u8) ![:0]u16 {
    const script_w = try std.unicode.utf8ToUtf16LeAlloc(alloc, powershell_init);
    defer alloc.free(script_w);
    const script_bytes = std.mem.sliceAsBytes(script_w);
    const enc = std.base64.standard.Encoder;
    const b64 = try alloc.alloc(u8, enc.calcSize(script_bytes.len));
    defer alloc.free(b64);
    _ = enc.encode(b64, script_bytes);

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    const quoted = try quoteArg(alloc, shell);
    defer alloc.free(quoted);
    try line.appendSlice(alloc, quoted);
    try line.appendSlice(alloc, " -NoExit -ExecutionPolicy Bypass -EncodedCommand ");
    try line.appendSlice(alloc, b64);
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, line.items);
}

fn buildCommandLine(alloc: std.mem.Allocator, opts: SpawnOptions) ![:0]u16 {
    if (opts.argv == null and isPowerShellShell(opts.shell))
        return buildPowerShellCommand(alloc, opts.shell);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    if (opts.argv) |args| {
        if (args.len == 0) return error.EmptyArgv;
        for (args, 0..) |arg, i| {
            if (i != 0) try line.append(alloc, ' ');
            const quoted = try quoteArg(alloc, arg);
            defer alloc.free(quoted);
            try line.appendSlice(alloc, quoted);
        }
    } else {
        const quoted = try quoteArg(alloc, opts.shell);
        defer alloc.free(quoted);
        try line.appendSlice(alloc, quoted);
    }
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, line.items);
}

fn envVar(name: []const u8, buf: []u16) ?[]const u16 {
    const w = std.unicode.utf8ToUtf16LeAllocZ(std.heap.page_allocator, name) catch return null;
    defer std.heap.page_allocator.free(w);
    const n = win.GetEnvironmentVariableW(w.ptr, buf.ptr, @intCast(buf.len));
    if (n == 0 or n >= buf.len) return null;
    return buf[0..n];
}

pub fn resolveHome(io: Io, gpa: std.mem.Allocator, environ: std.process.Environ) ![:0]const u8 {
    _ = io;
    _ = environ;
    var buf: [std.fs.max_path_bytes]u16 = undefined;
    if (envVar("USERPROFILE", &buf)) |v| {
        return std.unicode.utf16LeToUtf8AllocZ(gpa, v) catch return error.OutOfMemory;
    }
    var drive_buf: [64]u16 = undefined;
    var path_buf: [std.fs.max_path_bytes]u16 = undefined;
    const drive = envVar("HOMEDRIVE", &drive_buf);
    const home_path = envVar("HOMEPATH", &path_buf);
    if (drive != null and home_path != null) {
        var joined: [std.fs.max_path_bytes + 64]u16 = undefined;
        const d = drive.?;
        const p = home_path.?;
        @memcpy(joined[0..d.len], d);
        @memcpy(joined[d.len..][0..p.len], p);
        return std.unicode.utf16LeToUtf8AllocZ(gpa, joined[0 .. d.len + p.len]) catch return error.OutOfMemory;
    }
    return gpa.dupeSentinel(u8, "C:\\", 0);
}

const EnvEntry = struct {
    key: []u8,
    value: []u8,
};

fn eqlKeyIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

/// 构造 CreateProcessW 的 UTF-16 环境块：继承进程环境，过滤服务器凭据，
/// 覆盖 HOME/SHELL/TERM/COLORTERM，并应用 extra_env。
fn buildEnvironmentBlock(alloc: std.mem.Allocator, shell: []const u8, home: []const u8, extra_env: ?[]const EnvVar) ![]u16 {
    var entries: std.ArrayList(EnvEntry) = .empty;
    defer {
        for (entries.items) |e| {
            alloc.free(e.key);
            alloc.free(e.value);
        }
        entries.deinit(alloc);
    }

    const raw = win.GetEnvironmentStringsW() orelse return error.OutOfMemory;
    defer _ = win.FreeEnvironmentStringsW(raw);
    var p: [*:0]const u16 = raw;
    while (p[0] != 0) {
        const len = std.mem.len(p);
        const text = p[0..len];
        const search_from: usize = if (text[0] == '=') 1 else 0;
        const eq = std.mem.indexOfScalarPos(u16, text, search_from, '=');
        if (eq) |at| {
            if (at > 0) {
                const key = try std.unicode.wtf16LeToWtf8Alloc(alloc, text[0..at]);
                errdefer alloc.free(key);
                const value = try std.unicode.wtf16LeToWtf8Alloc(alloc, text[at + 1 ..]);
                errdefer alloc.free(value);
                if (!eqlKeyIgnoreCase(key, "MYTTY_PASSWORD")) {
                    try entries.append(alloc, .{ .key = key, .value = value });
                } else {
                    alloc.free(key);
                    alloc.free(value);
                }
            }
        }
        p = p + len + 1;
    }

    const set = struct {
        fn run(list: *std.ArrayList(EnvEntry), a: std.mem.Allocator, key: []const u8, value: []const u8) !void {
            for (list.items) |*e| {
                if (eqlKeyIgnoreCase(e.key, key)) {
                    const v = try a.dupe(u8, value);
                    a.free(e.value);
                    e.value = v;
                    return;
                }
            }
            const k = try a.dupe(u8, key);
            errdefer a.free(k);
            const v = try a.dupe(u8, value);
            try list.append(a, .{ .key = k, .value = v });
        }
    }.run;

    try set(&entries, alloc, "HOME", home);
    try set(&entries, alloc, "SHELL", shell);
    try set(&entries, alloc, "TERM", "xterm-256color");
    try set(&entries, alloc, "COLORTERM", "truecolor");
    if (extra_env) |vars| {
        for (vars) |v| try set(&entries, alloc, v.key, v.value);
    }

    std.mem.sort(EnvEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: EnvEntry, b: EnvEntry) bool {
            return std.ascii.lessThanIgnoreCase(a.key, b.key);
        }
    }.lessThan);

    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(alloc);
    for (entries.items) |e| {
        const item = try std.fmt.allocPrint(alloc, "{s}={s}", .{ e.key, e.value });
        defer alloc.free(item);
        const w = try std.unicode.utf8ToUtf16LeAllocZ(alloc, item);
        defer alloc.free(w);
        try out.appendSlice(alloc, w);
        try out.append(alloc, 0);
    }
    try out.append(alloc, 0);
    if (out.items.len == 1) try out.append(alloc, 0);
    return out.toOwnedSlice(alloc);
}

/// ConPTY（OpenConsole）在启动时有一个竞态：首个客户端如果在 VtIo 初始化完成前
/// 连上，伪终端会永久没有 VT 输出/输入（microsoft/terminal#20970）。健康实例在
/// 首个客户端接入后会立刻通过输出管道发送启动序列；如果 1 秒内一个字节都没有，
/// 就销毁并重试。
fn conptyOutputReady(handle: Handle) bool {
    if (handle.kind != .conpty) return true;
    var tries: u32 = 0;
    while (tries < 100) : (tries += 1) {
        var avail: win.DWORD = 0;
        if (!win.PeekNamedPipe(handle.read, null, 0, null, &avail, null).toBool()) {
            switch (win.GetLastError()) {
                .BROKEN_PIPE, .PIPE_NOT_CONNECTED => return true,
                else => return true,
            }
        }
        if (avail > 0) return true;
        if (handle.process) |proc| {
            if (win.WaitForSingleObject(proc, 0) == win.WAIT_OBJECT_0) return true;
        }
        win.Sleep(10);
    }
    return false;
}

pub fn spawn(io: Io, gpa: std.mem.Allocator, opts: SpawnOptions) SpawnError!Pty {
    ensureConpty(io, gpa) catch |err| {
        std.debug.print("conpty init failed: {t}\n", .{err});
        return error.OpenPtyFailed;
    };
    const max_attempts: u8 = 3;
    var attempt: u8 = 0;
    while (attempt < max_attempts) : (attempt += 1) {
        const pty = try spawnOnce(io, gpa, opts);
        const last = attempt + 1 >= max_attempts;
        if (last or conptyOutputReady(pty.master)) return pty;
        std.debug.print("conpty startup produced no output, retrying ({d}/{d})\n", .{ attempt + 1, max_attempts });
        terminateHandle(pty.master, pty.child);
        releaseHandle(pty.master, pty.child);
        win.Sleep(20);
    }
    return error.OpenPtyFailed;
}

fn spawnOnce(io: Io, gpa: std.mem.Allocator, opts: SpawnOptions) SpawnError!Pty {
    var input_read: win.HANDLE = undefined;
    var input_write: win.HANDLE = undefined;
    var output_read: win.HANDLE = undefined;
    var output_write: win.HANDLE = undefined;
    pipePair(&input_read, &input_write) catch return error.SystemResources;
    errdefer win.CloseHandle(input_read);
    errdefer win.CloseHandle(input_write);
    pipePair(&output_read, &output_write) catch return error.SystemResources;
    errdefer win.CloseHandle(output_read);
    errdefer win.CloseHandle(output_write);

    var hpc: win.HPCON = undefined;
    const size = win.COORD{
        .X = @intCast(@min(opts.cols, std.math.maxInt(i16))),
        .Y = @intCast(@min(opts.rows, std.math.maxInt(i16))),
    };
    const hr = conpty_create.?(size, input_read, output_write, 0, &hpc);
    if (hr < 0) return error.OpenPtyFailed;
    errdefer closePseudoConsole(hpc);
    // 给 OpenConsole 一点时间完成 VtIo 初始化，降低首个客户端过早接入触发
    // microsoft/terminal#20970 竞态的概率；真正兜底靠上面的输出探测重试。
    win.Sleep(25);

    const cmd = buildCommandLine(gpa, opts) catch |err| return err;
    defer gpa.free(cmd);

    const home = resolveHome(io, gpa, opts.environ) catch |err| return err;
    defer gpa.free(home);
    const env_block = buildEnvironmentBlock(gpa, opts.shell, home, opts.extra_env) catch |err| return err;
    defer gpa.free(env_block);

    const cwd_w = std.unicode.utf8ToUtf16LeAllocZ(gpa, home) catch |err| return err;
    defer gpa.free(cwd_w);

    var attr_size: usize = 0;
    _ = win.InitializeProcThreadAttributeList(null, 1, 0, &attr_size);
    const attr_words = (attr_size + @sizeOf(usize) - 1) / @sizeOf(usize);
    const attr_mem = gpa.alloc(usize, attr_words) catch |err| return err;
    defer gpa.free(attr_mem);
    const attr_ptr: *anyopaque = @ptrCast(attr_mem.ptr);
    if (!win.InitializeProcThreadAttributeList(attr_ptr, 1, 0, &attr_size).toBool())
        return error.OpenPtyFailed;
    defer win.DeleteProcThreadAttributeList(attr_ptr);
    if (!win.UpdateProcThreadAttribute(attr_ptr, 0, win.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, hpc, @sizeOf(win.HPCON), null, null).toBool())
        return error.OpenPtyFailed;

    var si = std.mem.zeroes(win.STARTUPINFOEXW);
    si.StartupInfo.cb = @sizeOf(win.STARTUPINFOEXW);
    // 显式清空标准句柄：否则父进程被重定向的 stdin/stdout 会被复制给子进程，
    // 子进程输出不经过 ConPTY，终端里只能看到 conhost 的输入回显。
    si.StartupInfo.dwFlags = win.STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = win.INVALID_HANDLE_VALUE;
    si.StartupInfo.hStdOutput = win.INVALID_HANDLE_VALUE;
    si.StartupInfo.hStdError = win.INVALID_HANDLE_VALUE;
    si.lpAttributeList = attr_ptr;
    var pi: win.PROCESS_INFORMATION = undefined;
    const ok = win.CreateProcessW(
        null,
        cmd.ptr,
        null,
        null,
        .FALSE,
        .{
            .extended_startupinfo_present = true,
            .create_unicode_environment = true,
            .create_suspended = true,
        },
        env_block.ptr,
        cwd_w.ptr,
        &si.StartupInfo,
        &pi,
    );
    if (!ok.toBool()) return error.ForkFailed;
    errdefer {
        _ = win.TerminateProcess(pi.hProcess, 1);
        win.CloseHandle(pi.hProcess);
        win.CloseHandle(pi.hThread);
    }

    var job: ?win.HANDLE = null;
    if (win.CreateJobObjectW(null, null)) |j| {
        if (win.AssignProcessToJobObject(j, pi.hProcess).toBool()) {
            var info = std.mem.zeroes(win.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
            info.BasicLimitInformation.LimitFlags = win.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            _ = win.SetInformationJobObject(
                j,
                win.JobObjectExtendedLimitInformation,
                @ptrCast(&info),
                @sizeOf(win.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
            );
            job = j;
        } else {
            std.debug.print("AssignProcessToJobObject failed: {d}\n", .{@backingInt(win.GetLastError())});
            win.CloseHandle(j);
        }
    }
    errdefer if (job) |j| win.CloseHandle(j);

    const is_powershell = opts.argv == null and isPowerShellShell(opts.shell);
    if (is_powershell and pi.dwProcessId != 0) deletePowerShellCwd(pi.dwProcessId);
    _ = win.ResumeThread(pi.hThread);
    win.CloseHandle(pi.hThread);
    win.CloseHandle(input_read);
    win.CloseHandle(output_write);

    return .{
        .master = .{
            .kind = .conpty,
            .read = output_read,
            .write = input_write,
            .hpc = hpc,
            .process = pi.hProcess,
            .job = job,
            .pid = pi.dwProcessId,
            .powershell = is_powershell,
        },
        .child = @intCast(pi.dwProcessId),
    };
}

pub fn isValid(handle: Handle) bool {
    return handle.kind != .invalid;
}

pub fn resize(handle: Handle, cols: u16, rows: u16) void {
    if (cols < 2 or rows < 1) return;
    if (handle.hpc) |hpc| {
        if (conpty_resize) |resize_console| {
            _ = resize_console(hpc, .{
                .X = @intCast(@min(cols, std.math.maxInt(i16))),
                .Y = @intCast(@min(rows, std.math.maxInt(i16))),
            });
        }
    }
}

const WriteWatch = struct {
    event: win.HANDLE,
    thread: win.HANDLE,
    timed_out: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn writeWatch(watch: *WriteWatch) void {
    if (win.WaitForSingleObject(watch.event, 10_000) == win.WAIT_TIMEOUT) {
        watch.timed_out.store(true, .release);
        _ = win.CancelSynchronousIo(watch.thread);
    }
}

fn writeChunk(handle: Handle, ptr: [*]const u8, len: usize) !void {
    var written: win.DWORD = 0;
    var thread: ?win.HANDLE = null;
    var event: ?win.HANDLE = null;
    var watch: WriteWatch = undefined;
    var watcher: ?std.Thread = null;
    if (len > 4096) {
        var thread_handle: win.HANDLE = undefined;
        if (win.DuplicateHandle(win.GetCurrentProcess(), win.GetCurrentThread(), win.GetCurrentProcess(), &thread_handle, 0, .FALSE, win.DUPLICATE_SAME_ACCESS).toBool()) {
            thread = thread_handle;
        }
        if (thread != null) {
            event = win.CreateEventW(null, .TRUE, .FALSE, null) orelse null;
            if (event == null) {
                win.CloseHandle(thread.?);
                thread = null;
            }
        }
        if (thread != null and event != null) {
            watch = .{ .event = event.?, .thread = thread.? };
            watcher = std.Thread.spawn(.{ .stack_size = 64 * 1024 }, writeWatch, .{&watch}) catch null;
            if (watcher == null) {
                win.CloseHandle(event.?);
                win.CloseHandle(thread.?);
                event = null;
                thread = null;
            }
        }
    }
    const ok = win.WriteFile(handle.write, ptr, @intCast(len), &written, null).toBool();
    const timed_out = if (watcher != null) watch.timed_out.load(.acquire) else false;
    if (watcher) |t| {
        if (event) |ev| _ = win.SetEvent(ev);
        t.join();
    }
    if (event) |ev| win.CloseHandle(ev);
    if (thread) |th| win.CloseHandle(th);
    if (!ok) return if (timed_out) error.WriteTimeout else error.WriteFailed;
    if (written == 0) return error.WriteFailed;
}

pub fn writeAll(handle: Handle, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const remaining = data.len - off;
        // 大块输入才需要可取消：小写入不会填满管道缓冲。
        if (remaining <= 4096) {
            var written: win.DWORD = 0;
            if (!win.WriteFile(handle.write, data[off..].ptr, @intCast(remaining), &written, null).toBool())
                return error.WriteFailed;
            if (written == 0) return error.WriteFailed;
            off += written;
            continue;
        }
        const n: usize = @min(remaining, @as(usize, std.math.maxInt(win.DWORD)));
        try writeChunk(handle, data[off..].ptr, n);
        off += n;
    }
}

fn peekAvailable(handle: win.HANDLE, avail: *win.DWORD) !void {
    if (win.PeekNamedPipe(handle, null, 0, null, avail, null).toBool()) return;
    switch (win.GetLastError()) {
        .BROKEN_PIPE, .PIPE_NOT_CONNECTED => return error.EndOfStream,
        else => return error.ReadFailed,
    }
}

pub fn read(handle: Handle, buf: []u8) !usize {
    var avail: win.DWORD = 0;
    peekAvailable(handle.read, &avail) catch |err| switch (err) {
        error.EndOfStream => return 0,
        else => return err,
    };
    if (avail == 0) return error.WouldBlock;
    const want: usize = @min(@min(buf.len, @as(usize, avail)), std.math.maxInt(win.DWORD));
    var got: win.DWORD = 0;
    if (!win.ReadFile(handle.read, buf.ptr, @intCast(want), &got, null).toBool())
        return error.ReadFailed;
    return got;
}

pub fn readBlocking(handle: Handle, buf: []u8) !usize {
    var got: win.DWORD = 0;
    const want: usize = @min(buf.len, std.math.maxInt(win.DWORD));
    if (!win.ReadFile(handle.read, buf.ptr, @intCast(want), &got, null).toBool())
        return error.ReadFailed;
    return got;
}

pub fn hasMoreReadable(handle: Handle) bool {
    var avail: win.DWORD = 0;
    peekAvailable(handle.read, &avail) catch return false;
    return avail > 0;
}

pub fn waitHandleEvent(io: Io, handle: Handle, wake: *Waker, timeout_ms: i32) !WaitResult {
    _ = io;
    if (handle.kind == .invalid) return .handle;
    var handles: [2]win.HANDLE = undefined;
    var count: win.DWORD = 0;
    var wake_index: ?win.DWORD = null;
    if (wake.event) |ev| {
        wake_index = count;
        handles[count] = ev;
        count += 1;
    }
    const handle_index = count;
    handles[count] = handle.read;
    count += 1;
    const wait_ms: win.DWORD = if (timeout_ms < 0) win.INFINITE else @intCast(timeout_ms);
    const rc = win.WaitForMultipleObjects(count, &handles, .FALSE, wait_ms);
    if (rc == win.WAIT_TIMEOUT) return .timeout;
    if (wake_index) |wi| {
        if (rc == win.WAIT_OBJECT_0 + wi) return .wake;
    }
    if (rc == win.WAIT_OBJECT_0 + handle_index) return .handle;
    return error.WaitFailed;
}

pub fn reap(child: ProcessId) void {
    _ = child;
}

pub fn terminateHandle(handle: Handle, child: ProcessId) void {
    _ = child;
    if (handle.job) |j| {
        _ = win.TerminateJobObject(j, 1);
    } else if (handle.process) |p| {
        _ = win.TerminateProcess(p, 1);
    }
}

pub fn releaseHandle(handle: Handle, child: ProcessId) void {
    _ = child;
    if (handle.kind != .conpty) return;
    if (handle.powershell and handle.pid != 0) deletePowerShellCwd(handle.pid);
    // 先关掉伪终端两端，让 conhost 的读写立即结束，再 ClosePseudoConsole，
    // 避免没有读端时 ClosePseudoConsole 阻塞在未刷出的终端输出上。
    win.CloseHandle(handle.read);
    win.CloseHandle(handle.write);
    if (handle.hpc) |h| closePseudoConsole(h);
    if (handle.process) |p| {
        _ = win.WaitForSingleObject(p, 5000);
        win.CloseHandle(p);
    }
    if (handle.job) |j| win.CloseHandle(j);
}

pub fn closePseudoConsole(hpc: win.HPCON) void {
    if (conpty_close) |close_console| close_console(hpc);
}

pub fn closeHandle(handle: Handle) void {
    switch (handle.kind) {
        .invalid => {},
        .pair => {
            win.CloseHandle(handle.read);
            win.CloseHandle(handle.write);
        },
        .conpty => {
            terminateHandle(handle, 0);
            releaseHandle(handle, 0);
        },
    }
}

pub fn createDuplex(io: Io, alloc: std.mem.Allocator) !Duplex {
    _ = io;
    _ = alloc;
    var session_read: win.HANDLE = undefined;
    var conn_write: win.HANDLE = undefined;
    var conn_read: win.HANDLE = undefined;
    var session_write: win.HANDLE = undefined;
    try pipePair(&session_read, &conn_write);
    errdefer {
        win.CloseHandle(session_read);
        win.CloseHandle(conn_write);
    }
    try pipePair(&conn_read, &session_write);
    return .{
        .session = .{
            .kind = .pair,
            .read = session_read,
            .write = session_write,
        },
        .conn = .{
            .kind = .pair,
            .read = conn_read,
            .write = conn_write,
        },
    };
}

fn toVirtualPath(utf8: []const u8, buf: []u8) ?usize {
    if (buf.len < utf8.len + 2) return null;
    var pos: usize = 0;
    var start: usize = 0;
    if (utf8.len >= 2 and utf8[1] == ':') {
        buf[0] = '/';
        buf[1] = std.ascii.toUpper(utf8[0]);
        buf[2] = ':';
        pos = 3;
        start = 2;
    }
    for (utf8[start..]) |c| {
        buf[pos] = if (c == '\\') '/' else c;
        pos += 1;
    }
    return pos;
}

/// 把 shell 报出的绝对路径解析成磁盘上的真实大小写（GetLongPathNameW），
/// 再转成虚拟路径。Windows 文件树按实际目录名显示，shell 里 `cd c:\windows`
/// 保留输入大小写时也能对上 C:/Windows。
threadlocal var cwd_cache_raw: [std.fs.max_path_bytes]u8 = undefined;
threadlocal var cwd_cache_raw_len: usize = 0;
threadlocal var cwd_cache_out: [std.fs.max_path_bytes]u8 = undefined;
threadlocal var cwd_cache_out_len: usize = 0;

fn canonicalVirtualPath(raw_utf8: []const u8, buf: []u8) ?usize {
    // 输出 cwd 时每 100ms 轮询一次；网络目录上的 GetLongPathNameW 可能阻塞，
    // 路径未变时直接用本线程上一次的结果。
    if (raw_utf8.len <= cwd_cache_raw.len and
        raw_utf8.len == cwd_cache_raw_len and
        std.mem.eql(u8, cwd_cache_raw[0..raw_utf8.len], raw_utf8))
    {
        const n = @min(cwd_cache_out_len, buf.len);
        @memcpy(buf[0..n], cwd_cache_out[0..n]);
        return n;
    }
    var raw_w: [std.fs.max_path_bytes]u16 = undefined;
    var n: ?usize = null;
    if (std.unicode.utf8ToUtf16Le(&raw_w, raw_utf8)) |raw_len| {
        if (raw_len < raw_w.len) {
            raw_w[raw_len] = 0;
            var long_w: [std.fs.max_path_bytes]u16 = undefined;
            const got = win.GetLongPathNameW(raw_w[0..raw_len :0].ptr, &long_w, @intCast(long_w.len));
            const chosen_w = if (got > 0 and got < long_w.len) long_w[0..@intCast(got)] else raw_w[0..raw_len];
            var utf8_buf: [3 * std.fs.max_path_bytes]u8 = undefined;
            const n8 = std.unicode.wtf16LeToWtf8(&utf8_buf, chosen_w);
            n = toVirtualPath(utf8_buf[0..n8], buf);
        }
    } else |_| {}
    if (n == null) n = toVirtualPath(raw_utf8, buf);
    if (n) |len| {
        if (raw_utf8.len <= cwd_cache_raw.len and len <= cwd_cache_out.len) {
            @memcpy(cwd_cache_raw[0..raw_utf8.len], raw_utf8);
            cwd_cache_raw_len = raw_utf8.len;
            @memcpy(cwd_cache_out[0..len], buf[0..len]);
            cwd_cache_out_len = len;
        }
    }
    return n;
}

fn powershellSidecarPath(alloc: std.mem.Allocator, pid: u32) ![]u8 {
    var home_buf: [std.fs.max_path_bytes]u16 = undefined;
    const home = envVar("USERPROFILE", &home_buf) orelse return error.NoHome;
    const home_u8 = try std.unicode.wtf16LeToWtf8Alloc(alloc, home);
    defer alloc.free(home_u8);
    const trimmed = std.mem.trimEnd(u8, home_u8, "\\/");
    return std.fmt.allocPrint(alloc, "{s}\\.cache\\my-tty\\cwd-{d}.txt", .{ trimmed, pid });
}

fn deletePowerShellCwd(pid: u32) void {
    const pa = std.heap.page_allocator;
    const path = powershellSidecarPath(pa, pid) catch return;
    defer pa.free(path);
    const path_w = std.unicode.utf8ToUtf16LeAllocZ(pa, path) catch return;
    defer pa.free(path_w);
    _ = win.DeleteFileW(path_w.ptr);
}

fn readPowerShellCwd(pid: u32, buf: []u8) ?usize {
    const pa = std.heap.page_allocator;
    const path = powershellSidecarPath(pa, pid) catch return null;
    defer pa.free(path);
    const path_w = std.unicode.utf8ToUtf16LeAllocZ(pa, path) catch return null;
    defer pa.free(path_w);
    const file = win.CreateFileW(path_w.ptr, 0x80000000, 0x7, null, 3, 0x80, null) orelse return null;
    if (file == win.INVALID_HANDLE_VALUE) return null;
    defer win.CloseHandle(file);
    var raw: [std.fs.max_path_bytes]u8 = undefined;
    var got: win.DWORD = 0;
    if (!win.ReadFile(file, &raw, @intCast(raw.len), &got, null).toBool() or got == 0) return null;
    var text = raw[0..@intCast(got)];
    while (text.len > 0 and (text[text.len - 1] == '\r' or text[text.len - 1] == '\n' or text[text.len - 1] == 0))
        text = text[0 .. text.len - 1];
    if (text.len == 0) return null;
    return canonicalVirtualPath(text, buf);
}

/// 读取 shell 进程当前目录（PEB.ProcessParameters.CurrentDirectory.DosPath），
/// 转成与前端文件系统一致的虚拟绝对路径 `/C:/Users/...`。PowerShell 不会在
/// Set-Location 时更新 PEB，优先读 prompt 写入的 sidecar 文件。
pub fn readCwd(io: Io, handle: Handle, child: ProcessId, buf: []u8) ?usize {
    _ = io;
    if (handle.powershell and handle.pid != 0) {
        if (readPowerShellCwd(handle.pid, buf)) |n| return n;
    }
    _ = child;
    const process = handle.process orelse return null;
    var pbi: win.PROCESS_BASIC_INFORMATION = undefined;
    const st = win.NtQueryInformationProcess(process, 0, &pbi, @sizeOf(win.PROCESS_BASIC_INFORMATION), null);
    if (st != .SUCCESS) return null;
    const peb = pbi.PebBaseAddress orelse return null;
    var wow64: win.BOOL = .FALSE;
    const child32 = win.IsWow64Process(process, &wow64).toBool() and wow64.toBool();
    const is64 = @sizeOf(usize) == 8 and !child32;
    const params_off: usize = if (is64) 0x20 else 0x10;
    const curdir_off: usize = if (is64) 0x38 else 0x24;
    const buffer_off: usize = if (is64) 0x40 else 0x28;

    var params: usize = 0;
    if (!win.ReadProcessMemory(process, @ptrFromInt(@intFromPtr(peb) + params_off), &params, @sizeOf(usize), null).toBool())
        return null;
    if (params == 0) return null;

    var raw_len: [2]u8 = undefined;
    if (!win.ReadProcessMemory(process, @ptrFromInt(params + curdir_off), &raw_len, 2, null).toBool())
        return null;
    var len: u16 = 0;
    @memcpy(std.mem.asBytes(&len), &raw_len);
    if (len == 0 or len > std.fs.max_path_bytes * 2 or (len & 1) != 0) return null;

    var path_ptr: usize = 0;
    if (!win.ReadProcessMemory(process, @ptrFromInt(params + buffer_off), &path_ptr, @sizeOf(usize), null).toBool())
        return null;
    if (path_ptr == 0) return null;

    var wide: [std.fs.max_path_bytes]u16 = undefined;
    // UNICODE_STRING.Length 是字节数，不是 UTF-16 码元数。
    const nbytes: usize = len;
    if (!win.ReadProcessMemory(process, @ptrFromInt(path_ptr), &wide, nbytes, null).toBool())
        return null;
    const utf8 = std.unicode.utf16LeToUtf8Alloc(std.heap.page_allocator, wide[0 .. nbytes / 2]) catch return null;
    defer std.heap.page_allocator.free(utf8);
    return canonicalVirtualPath(utf8, buf);
}
