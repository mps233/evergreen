# 上游巡检：agent 指令与踩坑记录

Claude Code / agent 进入本目录工作时，先读这两份：

- [README.md](README.md)：流水线结构、三个开关、手动命令。
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md)：接入过程中实际走过的 28 条错路，含根因和修复。

## 给后续 agent 的硬规则

1. Bash 里变量后紧跟中文标点，一律写 `${VAR}`，否则报 `unbound variable`。
2. 新增可写目录时，先改 `hooks/guard.cjs` 或 `hooks/apply-guard.cjs` 的 `writable()`，再改 prompt，最后改轮询/合并路径——三处必须一致。
3. herdr pane 是资源不是槽位：分配前确认 `agent == null`，否则 `agent_pane_busy`。
4. agent 生命周期分四段：启动 → 就绪 → 下发 prompt → 轮询产物。不要把下发和等待合并成一步。
5. 每个 worktree 用自己的 npm cache（`--cache <worktree>/.npm-cache`），复用的 worktree 装依赖前先删 `node_modules`；
   并且 `.npm-cache/` 必须在提交前排除，否则会随 `git add -A` 进入提交。
6. **apply 会话固定三类，不按 target 建会话**：前端（npm/registry）、后端（Go）、运行时（external）。
   前端一次安装所有 npm target；后端一次处理所有 Go target。每轮仍用带时间戳的分支和独立 worktree，
   agent/pane 名称固定为 `apply-frontend` / `apply-backend` / `apply-runtime`。
7. 合并 main 只在 `merge-worktree` 里做，永远不碰用户主工作区。
8. 推送 main 会触发 Docker `latest` 发布，属于对外动作；**默认 `autoMergeToMain: false`**。
   2026-11-27 用户已明确授权开启，当前 `state.json` 为 `true`；再次修改前必须重新向用户确认，
   不要用其他工具绕过权限层。
9. 客户端测试必须带 `NODE_OPTIONS=--no-experimental-webstorage`（Node 26 的 WebStorage 会遮蔽 jsdom 的 localStorage）。
10. **活动监测是独立只读线**：不改代码、不触发 MAA/ADB/scrcpy，只写 `reports/activity-*.md` 和 `activity-state.json`。大表（activity/stage/item）只用 jq 过滤，不要把整表读进上下文。
11. **研究探索是独立只读线**：不安装依赖、不改代码、不自动接入；只写 `reports/research-*.md` 和 `research-state.json`。GitHub 搜索表达式必须用单引号包起来，否则守卫会把 `>` 当成重定向。
12. **agent 不写 `state.json` 或 `decisions.md`**。巡检在**报告阶段**就把每条 `| review |` 写成
    `reports/decisions-proposed-<日期>-<分组>.md` 的一行；人确认后运行
    `bin/decide.sh <target> <Y|N|W|M> "理由"`（版本可省略，自动从提案/报告取）。
13. `decisions.md` 只由人 / `decide.sh` / `classify.sh` 写；`apply.sh` 对每行做 DENY、`targets.json` 和生态校验，
    external target 不走 apply，用 `manual` 终态。
14. 四个守卫共用 `hooks/lib/guard-core.cjs`，由 `hooks/run-guard.sh` fail-closed 挂载。
    任何放开限制先改 core，再跑 `node hooks/selftest.cjs`；不要恢复“按分号切段后提前 return allow”的写法。
15. 一次 Bash 只跑一条命令；不要用 `;`、`&&`、`|`、重定向、`$()`、反引号或环境变量赋值。
    Grep/Glob 必须给 `path`；`rg/grep/ls/jq` 必须带子目录路径；不要读 `data/`、`.env*`、`secret.key`。
16. apply worktree 基于 `origin/main`（不是本地 main）；git 写操作带 `git -C <worktree>`，
    npm 带 `--prefix <worktree>/client --cache <worktree>/.npm-cache`，go 带 `go -C <worktree>/go`。
17. 操作入口固定为：`bin/status.sh`（只读健康检查）、`bin/pending.sh`（只读待办）、
    `bin/decide.sh`（唯一人工裁决入口，接受 Y/N/W/M/V）。不要在别处新增平行实现。
18. 通知统一走 `bin/notify.sh`（herdr → osascript → terminal-notifier 兜底）；
    脚本里不要再直接调用 `herdr notification show`。
19. 报告标题 `### <target> ...` 的 target 必须是 `targets.json` 的 key（如 `mygo`），
    不要写 `owner/repo`；`pending.sh` / `decide.sh` 按 key 匹配。
20. `visual-hold.json` 里的 target 需要同版本 `visual-ok` 才允许 merge；
    没有确认时 `merge.sh` 跳过、`pending.sh` 显示命令。回滚用 `bin/rollback.sh`。
21. apply 记录必须按轮独立：`reports/apply-<批次>-<时间戳>.json`；`merge.sh` 优先读它，
    旧批次回退到 `apply-<批次>.json`。`batches` 也必须按轮独立，不能覆盖。
22. `bin/gc.sh` 只删除 HEAD 已是 origin/main 祖先的 worktree，未合并的永远保留；
    它由 daily 以 `--days 1` 自动运行。不要用 `rm -rf worktrees` 代替它，也不要在
    流水线锁存在时清理。
23. `bin/status-watch.sh` 是定时告警入口：按 digest 去重、恢复时通知；
    `lastRun.status` 现在会写 `ok/partial/failed`，分组缺失或格式异常不再伪装成 ok。
24. apply 的 Bash 必须由 `CLAUDE_CODE_SHELL_PREFIX=bin/sandbox-prefix.sh` 执行；
    `apply-guard` 会拒绝没有该 env 的 Bash。不要覆盖/清空它，也不要绕过 sandbox。
25. merge/rollback 验证必须走 `bin/sandbox-run.sh`；sandbox-exec/profile 缺失时 fail closed，
    绝不回退到宿主机直接跑 npm/go。
26. `git worktree add` 必须带 `--no-track`；`git push` 不加 `-u`；
    `GOFLAGS=-buildvcs=false` 由 wrapper 设置，不要覆盖。
27. 改 profile 后跑 `bin/sandbox-selftest.sh`；profile 内的路径是硬编码的，
    仓库搬家/改符号链接后必须重新生成。

## 给 agent 的会话约定

调度脚本不再把整份指令塞进首条消息：消息里只写
`请读取并执行 <prompt 文件>` 和本轮参数（日期、分组、报告路径）。
这样会话里看到的是短消息，完整规则只存在于 `prompt.md` / `activity-prompt.md` /
`research-prompt.md` / `apply-prompt.md`。

- 修改规则时只改对应 prompt 文件，不要改回 `$(cat ...)` 的内联方式。
- prompt 文件不要依赖 `{DATE}` 之类的模板替换；本轮参数以消息为准。

## 合并冲突策略

`merge.sh` 遇到冲突**不再中止整轮**：跳过该分支、继续合并其余，最后一次性推送；
被跳过的分支 JSON 标为 `conflict`，下一轮由实施阶段重建。

## 目录约定

| 路径 | 谁写 | 内容 |
| --- | --- | --- |
| `reports/YYYY-MM-DD-<group>.md` | 巡检 agent | 分组报告 |
| `reports/YYYY-MM-DD.md` | `watch.sh` | 合并后的主报告 |
| `reports/YYYY-MM-DD-applied-<批次>-<时间戳>.md` | 实施 agent | 人读执行记录 |
| `reports/apply-<批次>-<时间戳>.json` | 实施 agent | 每轮独立的机器记录；merge 优先读，旧批次回退 `apply-<批次>.json` |
| `visual-hold.json` | 人工 | 需要 `visual-ok` 才合并的 UI 风险 target |
| `.status-alert.json` | `status-watch.sh` | 告警去重状态（agent 不可写） |
| `cache/` | sandbox-prefix/run | Go/npm 缓存；仅在沙箱内可写 |
| `reports/batches-<时间戳>.json` | `apply.sh` | 每轮批次定义（dry-run 不写） |
| `reports/YYYY-MM-DD-applied-<时间戳>.md` | `apply.sh` | 所有执行记录合并 |
| `state.json` | `watch.sh` / `apply.sh` / `merge.sh` | 运行状态与开关（agent 不可写） |
| `decisions.md` | 人 + `bin/decide.sh` + `classify.sh` | `apply` 触发实施，合并后改成 `done`（agent 不可写） |
| `reports/decisions-proposed-*.md` | 巡检 agent（报告阶段） | 待你确认的 Y/N/W 建议，`decide.sh` 可自动取版本 |
| `reports/activity-YYYY-MM-DD.md` | 活动监测 agent | 活动适配报告 |
| `activity-state.json` | 活动监测 agent / `activity-watch.sh` | 三源 HEAD 与当前活动基线 |
| `reports/research-YYYY-MM-DD.md` | 研究 agent | 技术研究提案与跳过记录 |
| `research-state.json` | 研究 agent / `research-watch.sh` | 已评估候选与焦点轮换 |

## 守卫的可写范围

- 巡检 agent（`guard.cjs`）：只读仓库（`data/`、`.env*`、`secret.key` 除外）；只写
  `reports/YYYY-MM-DD-<分组>.md` 与 `reports/decisions-proposed-*.md`。
- 实施 agent（`apply-guard.cjs`）：Bash 统一套 sandbox-exec（`sandbox-prefix.sh`）；
  只写 `worktrees/`（排除 `.github/`、`data/`、`.env*`、
  `go/build/`、`go/Dockerfile`、`docker-compose.yml`）与 `reports/*-applied-*.md` /
  `reports/apply-<批次>-<时间戳>.json`；`git push` 只允许 `origin` 的 `upstream-watch/*` 同源 refspec；
  禁止 `merge`/`checkout`/`rebase`/`reset`/force push。
- 合并由 `bin/merge.sh` 独立执行，不经过 agent；它只接受带 `apply-<batch>.json` 记录、
  branch/targets 自洽、commit 在分支上的候选，并按 target+version 回写 decisions。
- 活动 agent（`activity-guard.cjs`）：只读仓库与官方/PRTS 页面；只写 `reports/activity-*.md`
  与 `activity-state.json`；禁止改代码、跑 MAA/ADB/scrcpy、写 `decisions.md`。
- 研究 agent（`research-guard.cjs`）：只读仓库与 GitHub/npm/Go 公共源；只写 `reports/research-*.md`
  与 `research-state.json`；禁止安装依赖、改代码、自动接入。
- 所有守卫通过 `hooks/run-guard.sh` 执行；守卫缺失/崩溃/空输出一律 deny。
- 回归测试：`node hooks/selftest.cjs`。
