### 修复

- 终端主字体改回完整 JetBrains Mono，补回原先 40 KB 子集删掉的 889 个码位（如 `⊞`、`⌫`、`≡`），减少缺字和右边被裁。
- 创建终端时只等待主字体；Nerd Font 和 JuliaMono 改为后台异步加载，不再阻塞首屏。4 Mbps、100 ms 延迟冷缓存实测，终端出现时间由约 4.4 秒降到约 0.24 秒。

### 变更

- 完整 JetBrains Mono 为 1362 个码位，比原子集大约 42 KB；ReleaseSafe + strip 后二进制仍约 3.4 MiB。
