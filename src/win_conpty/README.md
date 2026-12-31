# Bundled Windows ConPTY

Windows 构建内嵌以下文件（x86_64 与 arm64）：

- `conpty.dll` 来源：`Microsoft.Windows.Console.ConPTY` NuGet 包 `1.25.261109001`
  (`https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY/1.25.261109001`)
- `x64/conpty.dll`
  SHA-256 `e971856f89748dc3b458125e9afdd79b5e9574a7c937676116d3cbbd3b71f492`
- `arm64/conpty.dll`
  SHA-256 `3608cef830a1c4fbbf3981594ad3f64ebe2df6db98fe43a48a4ca7d2875d8959`
- `OpenConsole.exe` 来源：`microsoft/terminal` tag `v1.25.2733.0` 源码，MSVC Release
  (`WindowsTerminalOfficialBuild=true`, `WindowsTerminalBranding=Release`) 重新构建，
  并应用 `patches/0001-initialize-vtio-before-io-thread.patch`：把
  `VtIo::Initialize` 提前到创建 `ConsoleIoThread` 之前，修复首个客户端在初始化完成前
  接入导致 VT I/O 永久不启动的竞态（microsoft/terminal#20970）。
- `x64/OpenConsole.exe`
  SHA-256 `09dad7abf50b4904ad72589329e84a49e58395a7853b16262137f8e4b72b52ef`
- `arm64/OpenConsole.exe`
  SHA-256 `3c66572fd8f75c403e3f8150103d69d393028bbff286e1ccba45980a86be2f08`
- 许可证：MIT，见 `licenses/microsoft-conpty.txt`

32 位 Windows 没有内嵌 ConPTY（项目使用 64 位原子操作，不支持 32 位目标）。
没有使用 `1.25.261218001`：该版本在无 AVX 的 CPU 上会触发非法指令崩溃
（microsoft/terminal#21082）。
