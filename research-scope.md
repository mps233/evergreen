# 技术研究探索范围（P1）

> **历史文件（2026-11-27 迁移前）**：当前焦点与范围由 profile 和机器本地 `appendPrompt` 提供；本文件仅作资料参考。

目标：主动发现可以接入 La Pluma 的新技术、新库、新工具，**只出提案，不自动实施**。
和依赖巡检的区别：依赖巡检看“已用的东西有没有更新”，研究探索看“有什么我们还没用、但可能值得用”。

## 三个轮换焦点

| 焦点 | 看什么 | 典型搜索 |
| --- | --- | --- |
| `frontend` | React 19 生态、状态管理、动画、玻璃/UI 组件、虚拟列表、图表、PWA、测试、构建 | `topic:react`、`topic:framer-motion`、`topic:tailwindcss`、`topic:pwa`、`topic:vitest` |
| `backend-maa` | Go 生态、WebRTC/Pion、桌面壳、JSON 存储、调度、通知、图像处理、MAA/MaaFramework/Mower/PRTS | `topic:golang`、`topic:webrtc`、`topic:arknights`、`topic:maa`、`topic:arknights-mower` |
| `tooling-security` | Go/React 构建、lint、测试、打包、签名/公证、更新机制、供应链安全 | `topic:golang`、`topic:security`、`topic:supply-chain`、`topic:electron`、`topic:tauri` |

## 搜索源

- GitHub Search API：`gh api 'search/repositories?q=...&sort=updated&order=desc&per_page=15'`
- GitHub topics：`react`、`golang`、`arknights`、`maa`、`arknights-mower`、`webrtc`、`pwa`、`vitest`、`tauri`
- npm registry：`npm view <pkg>`、`npm search <text>`
- Go：`go list -m -versions <module>`、`pkg.go.dev`
- MAA 生态：`MaaAssistantArknights`、`MaaFramework`、`Mower`、`arknights-mower`、PRTS

## 评估标准

1. **真实缺口**：它解决 La Pluma 现在没有解决、或解决得不好的问题。
2. **许可证**：MIT / Apache-2.0 / BSD 优先；AGPL / GPL 必须明确标注风险。
3. **维护状态**：近 6 个月有提交或 release；不是归档仓库。
4. **依赖与体积**：不要为了小功能引入大框架；看 bundle / 模块数量。
5. **平台**：macOS 桌面 + Linux/Windows 构建是否可用。
6. **安全**：不要引入明显供应链风险、远程执行、无维护的包。
7. **替代方案**：和现有依赖、现有实现比较，说明为什么值得换/加。
8. **集成点**：能落到具体文件或模块，不写空泛的“可以提升体验”。

## 结论

- `adopt-candidate`：明确适合，风险低，能落到具体集成点。
- `research`：有潜力，但需要 PoC 或更多信息。
- `skip`：不适合，写清原因，避免下轮重复。

每轮最多 5 条提案；没有值得提的就写“本轮无提案”，不要凑数。
