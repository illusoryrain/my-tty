# 第三方组件

本项目的二进制内嵌并在发布包中分发以下第三方组件。发布包的 `licenses/`
目录包含下列许可证的完整文本；仓库内也保留了原始文件。

## xterm.js 及官方 addons

- 组件：`xterm.js`、`@xterm/addon-search`、`@xterm/addon-web-links`
- 许可证：MIT
- 完整文本：
  - `web/vendor/xterm/LICENSE`
  - `web/vendor/xterm/LICENSE.addon-search`
  - `web/vendor/xterm/LICENSE.addon-web-links`

## Microsoft Windows Console ConPTY

- 组件：`Microsoft.Windows.Console.ConPTY` 1.25.261109001 的 `conpty.dll` 与 `OpenConsole.exe`（Windows 版内嵌）
- 来源：`https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY/1.25.261109001`
- SHA-256（x64）：`conpty.dll` = `e971856f89748dc3b458125e9afdd79b5e9574a7c937676116d3cbbd3b71f492`；`OpenConsole.exe` = `b17e48b07ef153b420f0a6e178bacd31fb4c3390e21ae746586213fc0719a775`
- SHA-256（arm64）：`conpty.dll` = `3608cef830a1c4fbbf3981594ad3f64ebe2df6db98fe43a48a4ca7d2875d8959`；`OpenConsole.exe` = `c04334f450b5731930b63a28ac4da8a058367242dbcf2fb9b323ea25e5a23252`
- 许可证：MIT
- 完整文本：`licenses/microsoft-conpty.txt`

## Zig 标准库

- 组件：Zig 标准库（静态链接进二进制）
- 许可证：MIT
- 完整文本：`licenses/zig.txt`

## JetBrains Mono

- 组件：JetBrains Mono v2.304（Regular，woff2）
- 许可证：SIL Open Font License 1.1
- 完整文本：`web/vendor/fonts/OFL.txt`

## JetBrainsMono Nerd Font Mono

- 组件：JetBrainsMono Nerd Font Mono（完整字体，woff2）
- 许可证：SIL Open Font License 1.1（Nerd Fonts 补丁部分见下）
- 完整文本：`web/vendor/fonts/LICENSE.NerdFonts.txt`

## JuliaMono

- 组件：JuliaMono（完整字体，woff2）
- 许可证：SIL Open Font License 1.1（Reserved Font Name: JuliaMono）
- 完整文本：`web/vendor/fonts/LICENSE.JuliaMono.txt`

---

# Third-party components

The binary embeds and the release archives distribute the components below.
Full license texts are in the `licenses/` directory of each archive and in the
repository paths listed here.

- **xterm.js** and the official addons (`addon-search`, `addon-web-links`) —
  MIT; see `web/vendor/xterm/LICENSE*`.
- **Microsoft.Windows.Console.ConPTY 1.25.261109001** — MIT; source
  `https://www.nuget.org/packages/Microsoft.Windows.Console.ConPTY/1.25.261109001`,
  see `licenses/microsoft-conpty.txt`.
- **JetBrains Mono v2.304** — SIL Open Font License 1.1; see
  `web/vendor/fonts/OFL.txt`.
- **JetBrainsMono Nerd Font Mono** — SIL Open Font License 1.1; see
  `web/vendor/fonts/LICENSE.NerdFonts.txt`.
- **JuliaMono** — SIL Open Font License 1.1; see
  `web/vendor/fonts/LICENSE.JuliaMono.txt`.
