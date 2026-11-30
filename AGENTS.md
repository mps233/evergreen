# 上游巡检：agent 指令与踩坑记录

Claude Code / agent 进入本目录工作时，先读这两份：

- [README.md](README.md)：流水线结构、运行时开关、手动命令。
- [TROUBLESHOOTING.md](TROUBLESHOOTING.md)：接入过程中实际走过的 28 条错路，含根因和修复。

## 给后续 agent 的硬规则

1. Bash 里变量后紧跟中文标点，一律写 `${VAR}`，否则报 `unbound variable`。
2. 新增可写目录时，先改 `hooks/lib/guard-core.cjs` 的 `writable()`，再改 prompt，最后改轮询/合并路径——三处必须一致。
3. herdr pane 是资源不是槽位：分配前确认 `agent == null`，否则 `agent_pane_busy`。
4. agent 生命周期分四段：启动 → 就绪 → 下发 prompt → 轮询产物。不要把下发和等待合并成一步。
5. 每个 worktree 用自己的 npm cache（`--cache <worktree>/.npm-cache`），复用的 worktree 装依赖前先删 `node_modules`；
   并且 `.npm-cache/` 必须在提交前排除，否则会随 `git add -A` 进入提交。
6. **apply 会话固定三类，不按 target 建会话**：前端（npm/registry）、后端（Go）、运行时（external）。
   前端一次安装所有 npm target；后端一次处理所有 Go target。每轮仍用带时间戳的分支和独立 worktree，
   agent/pane 名称是 `<profile.herdr.applyAgentPrefix>-<category>`（live 为 `uw-apply-frontend` 等）；
   external target 不走 apply。
7. 合并 main 只在 `merge-worktree` 里做，永远不碰用户主工作区。
8. 推送 main 会触发 Docker `latest` 发布，属于对外动作；**默认 `autoMergeToMain: false`**。
   2026-11-27 用户已明确授权开启，当前 `state.json` 为 `true`；再次修改前必须重新向用户确认，
   不要用其他工具绕过权限层。
9. 客户端测试必须带 `NODE_OPTIONS=--no-experimental-webstorage`（Node 26 的 WebStorage 会遮蔽 jsdom 的 localStorage）。
10. **活动监测是独立只读线**：不改代码、不触发 MAA/ADB/scrcpy，只写 `reports/activity-*.md` 和 `activity-state.json`。大表（activity/stage/item）只用 jq 过滤，不要把整表读进上下文。
11. **研究探索是独立只读线**：不安装依赖、不改代码、不自动接入；只写 `reports/research-*.md` 和 `research-state.json`。GitHub 搜索表达式必须用单引号包起来，否则守卫会把 `>` 当成重定向。
12. **agent 不写 `state.json` 或 `decisions.md`**。巡检在**报告阶段**就把每条 `| review |` 写成
    `<runtime>/reports/decisions-proposed-<日期>-<分组>.md` 的一行；人确认后运行
    `bin/decide.sh <target> <Y|N|W|M|V> "理由"`（版本可省略，自动从提案/报告取）。
13. `decisions.md` 只由人 / `decide.sh` / `classify.sh` / `merge.sh`（合并后写 `done`、旧行写 `superseded`）/
    `clean-decisions.sh` 写；`apply.sh` 对每行做 DENY、`targets.json` 和生态校验，
    external target 不走 apply，用 `manual` 终态。
14. 四个守卫共用 `hooks/lib/guard-core.cjs`，由 `hooks/run-guard.sh` fail-closed 挂载。
    任何放开限制先改 core，再跑 `node hooks/selftest.cjs`；不要恢复“按分号切段后提前 return allow”的写法。
15. 一次 Bash 只跑一条命令；不要用 `;`、`&&`、`|`、重定向、`$()`、反引号或环境变量赋值。
    Grep/Glob 必须给 `path`；`rg/grep/ls/jq` 必须带子目录路径；不要读 `data/`、`.env*`、`secret.key`。
16. apply worktree 基于 `origin/main`（不是本地 main）；git 写操作带 `git -C <worktree>`，
    npm 带 `--prefix <worktree>/client --cache <worktree>/.npm-cache`，go 带 `go -C <worktree>/go`。
17. 操作入口：`bin/uw` 是主分发器（`status` / `pending` / `render` / `dashboard` / `web` / `launchd` / `doctor`）；
    `bin/status.sh`、`bin/pending.sh` 是它调用的只读底层脚本；人工裁决仍直接运行
    `bin/decide.sh`（唯一入口，接受 Y/N/W/M/V）。不要在别处新增平行实现。
18. 通知统一走 `bin/notify.sh`（herdr → osascript → terminal-notifier 兜底）；
    脚本里不要再直接调用 `herdr notification show`。
19. 报告标题 `### <target> ...` 的 target 必须是 `targets.json` 的 key（如 `mygo`），
    不要写 `owner/repo`；`pending.sh` / `decide.sh` 按 key 匹配。
20. `visual-hold` 由 profile 的 `policy.visualHold` 生成到 runtime；这些 target 需要同版本 `visual-ok` 才允许 merge；
    没有确认时 `merge.sh` 跳过、`pending.sh` 显示命令。不要手改 runtime 的 `visual-hold.json`（会被覆盖）。
21. apply 记录必须按轮独立：`reports/apply-<批次>-<时间戳>.json`；`merge.sh` 优先读它，
    旧批次回退到 `apply-<批次>.json`。`batches` 也必须按轮独立，不能覆盖。
22. `bin/gc.sh` 只删除 HEAD 已是 origin/main 祖先的 worktree，未合并的永远保留；
    它由 daily 以 `--days 1` 自动运行。不要用 `rm -rf worktrees` 代替它，也不要在
    流水线锁存在时清理；merge 锁在 `runtime/locks/.merge.lock`（旧位置 `runtime/.merge.lock` 也兼容）。
23. `bin/status-watch.sh` 是定时告警入口：按 digest 去重、恢复时通知；
    `lastRun.status` 现在会写 `ok/partial/failed`，分组缺失或格式异常不再伪装成 ok。
24. apply 的 Bash 必须由 `<runtime>/generated/sandbox/sandbox-prefix.sh` 执行；
    `apply-guard` 会拒绝没有该 env 的 Bash。不要覆盖/清空它，也不要绕过 sandbox。
    每轮 apply 会把当前 worktree/分支写进 `<runtime>/apply-slots/<category>.json`，
    guard 用 `UW_APPLY_SLOT` 读取它；不要手改槽文件。
25. merge/rollback 验证必须走 `<runtime>/generated/sandbox/sandbox-run.sh`；sandbox-exec/profile 缺失时 fail closed，
    绝不回退到宿主机直接跑 npm/go。
26. `git worktree add` 必须带 `--no-track`；`git push` 不加 `-u`；
    `GOFLAGS=-buildvcs=false` 由 wrapper 设置，不要覆盖。
27. 改 profile 后先跑 `bin/render-runtime.sh`（`uw render`），再跑 `bin/sandbox-selftest.sh`；
    generated 里的路径是硬编码的，仓库搬家/改符号链接后必须重新生成。
    `generated/launchd/` 由 render 管理：`labels.txt` 是当前 enabled job 的清单，旧 plist 会被删除；
    不要手放文件或手改 `labels.txt`。

## 给 agent 的会话约定

调度脚本不再把整份指令塞进首条消息：消息里只写
`请读取并执行 <prompt 文件>` 和本轮参数（日期、分组、报告路径）。
这样会话里看到的是短消息，完整规则只存在于 `prompts/watch.md` / `prompts/apply.md` /
`prompts/activity.md` / `prompts/research.md`；项目专属补充从机器本地 profile 的
`appendPrompt` 读取。仓库根的 `prompt.md` / `*-prompt.md` 是迁移前遗留，不参与运行时。

- 修改规则时只改对应 prompt 文件，不要改回 `$(cat ...)` 的内联方式。
- prompt 文件不要依赖 `{DATE}` 之类的模板替换；本轮参数以消息为准。

## 合并冲突策略

`merge.sh` 遇到冲突**不再中止整轮**：跳过该分支、继续合并其余，最后一次性推送；
被跳过的分支 JSON 标为 `conflict`，下一轮由实施阶段重建。

## 目录约定

| 路径（均在 `<runtime>/` 下，除非注明） | 谁写 | 内容 |
| --- | --- | --- |
| `reports/YYYY-MM-DD-<group>.md` | 巡检 agent | 分组报告 |
| `reports/YYYY-MM-DD.md` | `watch.sh` | 合并后的主报告 |
| `reports/YYYY-MM-DD-applied-<批次>-<时间戳>.md` | 实施 agent | 人读执行记录 |
| `reports/apply-<批次>-<时间戳>.json` | 实施 agent | 每轮独立的机器记录；merge 优先读，旧批次回退 `apply-<批次>.json` |
| `reports/batches-<时间戳>.json` | `apply.sh` | 每轮批次定义（dry-run 不写） |
| `reports/decisions-proposed-*.md` | 巡检 agent（报告阶段） | 待确认的 Y/N/W 建议，`decide.sh` 可自动取版本 |
| `reports/activity-YYYY-MM-DD.md` | 活动监测 agent | 活动适配报告 |
| `reports/research-YYYY-MM-DD.md` | 研究 agent | 技术研究提案与跳过记录 |
| `apply-slots/<category>.json` | `apply.sh` | 本轮 worktree/分支槽；guard 用 `UW_APPLY_SLOT` 读取 |
| `targets.json` / `groups.json` / `visual-hold.json` | `uw_ensure_runtime`（来自 profile） | 运行时派生配置，不要手改 |
| `.status-alert.json` | `status-watch.sh` | 告警去重状态（agent 不可写） |
| `cache/` | sandbox-prefix/run | Go/npm 缓存；仅在沙箱内可写 |
| `state.json` | `watch.sh` / `apply.sh` / `merge.sh` / `sync-installed.py` | 运行状态与开关（agent 不可写） |
| `decisions.md` | 人 + `decide.sh` + `classify.sh` + `merge.sh` + `clean-decisions.sh` | `apply` 触发实施，合并后改成 `done`（agent 不可写） |
| `activity-state.json` | 活动监测 agent / `activity-watch.sh` | 三源 HEAD 与当前活动基线 |
| `research-state.json` | 研究 agent / `research-watch.sh` | 已评估候选与焦点轮换 |
| `logs/` | 各入口脚本 | 运行日志 |

仓库根的 `targets.json`、`groups.json`、`visual-hold.json`、`prompt.md`、`watchlist.md` 等是迁移前遗留，
不参与运行时；不要把它们当配置入口。

## 守卫的可写范围

- 巡检 agent（`guard.cjs`）：只读仓库（`data/`、`.env*`、`secret.key` 除外）；只写
  `<runtime>/reports/YYYY-MM-DD-<分组>.md` 与 `<runtime>/reports/decisions-proposed-*.md`。
- 实施 agent（`apply-guard.cjs`）：Bash 统一套 sandbox-exec（`sandbox-prefix.sh`）；
  写操作绑定到 `<runtime>/apply-slots/<category>.json` 声明的本轮 worktree（排除 `.github/`、`data/`、
  `.env*`、`go/build/`、`go/Dockerfile`、`docker-compose.yml`）与
  `<runtime>/reports/*-applied-<批次>-<时间戳>.md` / `reports/apply-<批次>-<时间戳>.json`；
  `git push` 只允许 `origin` 的当前批次分支；禁止 `merge`/`checkout`/`rebase`/`reset`/force push。
- 合并由 `bin/merge.sh` 独立执行，不经过 agent；它只接受带 `apply-<batch>-<stamp>.json` 记录、
  branch/targets 自洽、commit 在分支上的候选，并按 target+version 回写 decisions。
- 活动 agent（`activity-guard.cjs`）：只读仓库与官方/PRTS 页面；只写 `<runtime>/reports/activity-*.md`
  与 `<runtime>/activity-state.json`；禁止改代码、跑 MAA/ADB/scrcpy、写 `decisions.md`。
- 研究 agent（`research-guard.cjs`）：只读仓库与 GitHub/npm/Go 公共源；只写 `<runtime>/reports/research-*.md`
  与 `<runtime>/research-state.json`；禁止安装依赖、改代码、自动接入。
- 所有守卫通过 `hooks/run-guard.sh` 执行；守卫缺失/崩溃/空输出一律 deny。
- 回归测试：`node hooks/selftest.cjs`、`node tests/containment-probe.js`、`bash bin/script-selftest.sh`。
