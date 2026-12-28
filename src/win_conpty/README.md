# Bundled Windows ConPTY

Windows 构建内嵌以下文件（x86_64 与 arm64）：

- 来源：`Microsoft.Windows.Console.ConPTY` NuGet 包 `1.25.261109001`
  (`https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY/1.25.261109001`)
- `x64/conpty.dll`
  SHA-256 `e971856f89748dc3b458125e9afdd79b5e9574a7c937676116d3cbbd3b71f492`
- `x64/OpenConsole.exe` (文件版本 1.25.2611.09001)
  SHA-256 `b17e48b07ef153b420f0a6e178bacd31fb4c3390e21ae746586213fc0719a775`
- `arm64/conpty.dll`
  SHA-256 `3608cef830a1c4fbbf3981594ad3f64ebe2df6db98fe43a48a4ca7d2875d8959`
- `arm64/OpenConsole.exe` (文件版本 1.25.2611.09001)
  SHA-256 `c04334f450b5731930b63a28ac4da8a058367242dbcf2fb9b323ea25e5a23252`
- 许可证：MIT，见 `licenses/microsoft-conpty.txt`

32 位 Windows 没有内嵌 ConPTY（项目使用 64 位原子操作，不支持 32 位目标）。
没有使用 `1.25.261218001`：该版本在无 AVX 的 CPU 上会触发非法指令崩溃
（microsoft/terminal#21082）。
