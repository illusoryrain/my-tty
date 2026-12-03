# 终端字体

| 文件 | 来源 | 许可证 | 大小 |
|---|---|---|---|
| `JetBrainsMono-Regular.woff2` | JetBrains Mono v2.304，子集化 | SIL OFL 1.1（`OFL.txt`） | 约 40 KB |
| `JetBrainsMonoNerdFontMono.woff2` | JetBrainsMono Nerd Font Mono v3.4.0，完整字体 | SIL OFL 1.1（`LICENSE.NerdFonts.txt`） | 约 950 KB |
| `DejaVuSansMono.woff2` | DejaVu Sans Mono，完整字体 | Bitstream Vera（`LICENSE.DejaVu.txt`） | 约 133 KB |

## 为什么有三套

xterm.js 6 的 DOM 渲染器按主字体测量单元格宽度。JetBrains Mono 覆盖方框线、
方块和部分箭头，但 Nerd Font 图标以及几何图形、数学符号、杂项技术符号等并不
完整。缺字时如果由系统字体补，字形宽度经常不是一格，右边会被下一格背景或行尾
裁掉。

三套字体按顺序配合：

1. `JetBrains Mono`：正常文字；
2. `JetBrainsMono Nerd Font Mono`：Nerd Font 图标；
3. `DejaVu Sans Mono`：前两者都没有的标准符号。

不做子集、不写 `unicode-range`，完全由字体自己的字符表决定覆盖；以后加符号
只要字体里有就不需要改代码。

## 为什么不只用 Nerd Font

Nerd Font 补丁主要增加私有区图标，不补 `▤`、`⌫`、`⎇`、`❖`、`⚙` 这类标准
Unicode 符号，所以还需要 DejaVu。

## 升级 / 重新生成

```sh
# JetBrains Mono：见上游 tag 对应的 TTF，子集化后放这里。
# Nerd Font：从 Nerd Fonts release 取 JetBrainsMonoNerdFontMono-Regular.ttf，
# 转成 woff2，保留全部字形。
# DejaVu：从系统 /usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf 转 woff2。
node - <<'EOF'
const fs = require("fs");
const subsetFont = require("subset-font");
(async () => {
  for (const [src, dst] of [
    ["JetBrainsMonoNerdFontMono-Regular.ttf", "web/vendor/fonts/JetBrainsMonoNerdFontMono.woff2"],
    ["/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", "web/vendor/fonts/DejaVuSansMono.woff2"],
  ]) {
    const buf = fs.readFileSync(src);
    const out = await subsetFont(buf, undefined, { targetFormat: "woff2", keepAllGlyphs: true });
    fs.writeFileSync(dst, out);
  }
})();
EOF
```

升级后跑 `zig test src/tests.zig`、`scripts/browser-test.sh`，并确认图标和标准符号
不再被右边裁掉。
