# 上游巡检（Upstream Watch）

每天自动检查 La Pluma 用到的 GitHub 仓库和外部工具是否有更新，读懂改了什么，判断要不要跟进。
**巡检全程只读**：不升级依赖、不改代码、不执行任何 MAA/ADB/scrcpy 副作用。巡检 agent 只把建议写进
`reports/decisions-proposed-<日期>-<分组>.md`；你确认后运行 `bin/decide.sh` 写入 `decisions.md`，
随后由 WatchPaths 触发实施。自动合并 main 已由用户明确授权开启（2026-11-27），
每个成功验证的升级分支会自动合并并推送 main，进而触发 Docker `latest` 发布。

## 每天怎么用

```bash
bash .agents/upstream-watch/bin/status.sh      # 今天/待办/锁/磁盘/计划，退出码 0/1/2
bash .agents/upstream-watch/bin/pending.sh     # 只看待决定、待实施、待合并
bash .agents/upstream-watch/bin/decide.sh vite Y "同意"   # Y/N/W/M/V；版本自动从提案/报告取
bash .agents/upstream-watch/bin/notify.sh "测试" --body "通知链路"  # 测试通知
```

- `status.sh` 只读；`0` = OK，`1` = 有警告，`2` = 有失败，可直接接监控。
- `decide.sh` 接受 `Y/N/W/M/V`（apply/ignore/watch/manual/visual-ok）；版本可省略。
- 巡检 agent 在**报告阶段**就写 `reports/decisions-proposed-<日期>-<分组>.md`，不用等你先回复。

## 结构

| 路径 | 作用 |
| --- | --- |
| `watchlist.md` | 人工维护的监控清单与判定规则 |
| `prompt.md` | 每轮交给巡检 agent 的只读指令 |
| `apply-prompt.md` | 实施 agent 的改代码、验证、提交、推送指令 |
| `decisions.md` | 裁决记录（人工 / `decide.sh` / `classify.sh` 写入，实施后变 done） |
| `bin/decide.sh` | 人工裁决入口：接受 Y/N/W/M，版本可自动补，校验 target 后写 `decisions.md` |
| `bin/status.sh` | 一屏健康检查：运行时间、待办、锁、磁盘、launchd、通知（只读，0/1/2 退出码） |
| `bin/pending.sh` | 只读待办：待决定 review、待实施 apply、待合并分支 |
| `bin/notify.sh` | 通知入口：herdr → macOS osascript → terminal-notifier 兜底 |
| `bin/selftest.sh` | decide/pending/clean/visual/notify 的回归测试（临时目录，不碰真实 decisions） |
| `bin/clean-decisions.sh` | 把已 done/ignore/manual 之前的旧 apply 行标成 superseded（默认 dry-run） |
| `bin/rollback.sh` | 在 rollback-worktree 里 revert、全量验证，`--push` 才推 main |
| `bin/gc.sh` | 清理已合并 worktree、本地分支、旧日志和 merge 缓存（默认 dry-run） |
| `bin/status-watch.sh` | 定时状态告警：汇总 status/pending，按 digest 去重，恢复时通知 |
| `bin/com.mps233.lapluma.status-watch.plist` | 每 6 小时跑一次 status-watch 的 launchd 任务 |
| `.status-alert.json` | status-watch 的告警去重状态 |
| `bin/lib/common.sh` | status/pending/decide 共享的只读解析与时间/路径工具 |
| `reports/decisions-proposed-*.md` | 巡检 agent 的建议，等你确认后用 `decide.sh` 落盘 |
| `state.json` | 机器状态：版本基线、上次运行、tab 与 agent 名、开关 |
| `groups.json` | 巡检分组，决定并行组数与每组 target |
| `reports/` | 主报告、分组报告、执行记录与 `apply-*.json` |
| `reports/apply-<批次>-<时间戳>.json` | 每轮独立实施记录（不再覆盖）；merge 优先读它，旧批次回退到 `apply-<批次>.json` |
| `reports/batches-<时间戳>.json` | 每轮批次清单（dry-run 不写） |
| `visual-hold.json` | 视觉风险 target；merge 需要同版本 `visual-ok` 才放行 |
| `hooks/guard.cjs` | 巡检阶段 PreToolUse 守卫（共享策略：只读仓库、只写报告/建议） |
| `hooks/apply-guard.cjs` | 实施阶段守卫（只写 worktree、只推 upstream-watch/*） |
| `hooks/lib/guard-core.cjs` | 四个守卫共享的 shell 词法、路径与命令白名单 |
| `hooks/run-guard.sh` | fail-closed 包装：守卫缺失/崩溃/空输出一律 deny |
| `hooks/selftest.cjs` | 守卫回归测试（159 条允许/拒绝用例） |
| `bin/upstream-watch-{local,net,git-local,git-net}.sb` | apply/merge 的 Seatbelt 沙箱 profile |
| `bin/sandbox-prefix.sh` | `CLAUDE_CODE_SHELL_PREFIX`：按命令选 profile，套 sandbox-exec |
| `bin/sandbox-run.sh` | merge/rollback 验证命令的 sandbox 包装 |
| `bin/sandbox-selftest.sh` | 沙箱回归：恶意子进程、网络、git、toolchain |
| `cache/` | apply/merge 共用的 Go/npm 沙箱缓存（可重建） |
| `claude-settings.json` / `apply-settings.json` | 把对应守卫挂进 Claude Code |
| `bin/watch.sh` | 巡检入口：并行分发、合并报告 |
| `bin/apply.sh` | 实施入口：按前端 / 后端 / 运行时三类分批处理 apply 条目 |
| `bin/merge.sh` | 合并入口：merge-worktree 内合并、验证、推 main |
| `bin/classify.sh` | 自动分类：把 `\| apply \|` 条目写进 decisions.md |
| `bin/apply-on-decision.sh` | decisions.md 变更触发器：debounce、加锁、实施后合并 |
| `bin/sync-installed.py` | 从 origin/main 的 lockfile / go.mod / maa version 同步 installed 基线 |
| `bin/sync-local-main.sh` | 巡检与合并后把主工作区快进到 origin/main（遇到重叠改动就放弃，不 reset） |
| `bin/com.mps233.lapluma.upstream-apply.plist` | decisions.md 的 launchd WatchPaths 任务 |
| `bin/daily.sh` | 每日流水线：巡检 → 分类 → 实施已有裁决 → 合并 |
| `activity-watchlist.md` | 明日方舟活动监测源与适配基准 |
| `activity-prompt.md` | 活动监测 agent 的只读指令 |
| `activity-state.json` | 活动监测基线（三源 HEAD、当前活动） |
| `hooks/activity-guard.cjs` | 活动监测守卫（只读 + 只写活动报告/状态） |
| `activity-settings.json` | 活动守卫配置 |
| `bin/activity-watch.sh` | 活动监测入口（独立 launchd，每天 09:37） |
| `bin/com.mps233.lapluma.activity-watch.plist` | 活动监测 launchd 任务 |
| `research-scope.md` | 研究探索范围与三个轮换焦点 |
| `research-prompt.md` | 研究 scout 的只读指令 |
| `research-state.json` | 已评估候选与焦点轮换 |
| `hooks/research-guard.cjs` | 研究守卫（只读 + 只写研究报告/状态） |
| `research-settings.json` | 研究守卫配置 |
| `bin/research-watch.sh` | 研究探索入口（每天 10:07） |
| `bin/com.mps233.lapluma.research-watch.plist` | 研究探索 launchd 任务 |
| `AGENTS.md` | 给后续 agent 的硬规则与目录约定 |
| `TROUBLESHOOTING.md` | 接入过程中实际走过的 28 条错路 |
| `logs/` | 运行日志 |

## 巡检结果如何分流

报告里的每条 `###` 条目带一个标记，决定它走哪条路：

| 标记 | 含义 | 处理 |
| --- | --- | --- |
| `| apply |` | 日常维护：同 major 的 patch/minor、无新 API、无我们使用的 breaking | `classify.sh` 直接写进 `decisions.md`，自动实施，**不打扰你** |
| `| review |` | 需要决策：跨 major、上游新增可采用的 API、需要改我们的代码、pinned 工具 | 巡检 agent 在 Upstream Watch tab 直接问你 Y/N/W；它在报告阶段就写 `reports/decisions-proposed-*.md`，你运行 `decide.sh` 写入 `decisions.md` |

`classify.sh` 另有硬编码的 DENY 列表（scrcpy / MaaCore / maa-cli / MaaResource /
ArknightsGameData / islandcn），即使报告误标成 `apply` 也不会自动实施。

## 工作流

```
每天 09:07
  ├─ 巡检（只读，4 组并行）→ reports/YYYY-MM-DD.md
  ├─ 自动分类：| apply | → decisions.md（日常维护，不问人）
  ├─ 实施已有裁决 → worktree → 测试 → commit → push 分支
  └─ 合并 → merge-worktree → 全量验证 → push main

你在 Upstream Watch tab 回复 Y/N/W
  └─ 巡检 agent 写 reports/decisions-proposed-<日期>-<分组>.md
       └─ 你运行 bin/decide.sh <target> <version> <action> "<理由>"
            └─ launchd WatchPaths → apply-on-decision.sh → 实施
                 （autoMergeToMain=true：自动合并并推送 main）
```

1. 巡检 agent 在 `Upstream Watch` tab 里 4 组并行跑，产出报告。
2. 报告里的 `| review |` 条目直接在对应巡检会话里回复 Y/N/W；巡检 agent 把建议写进
   `reports/decisions-proposed-<日期>-<分组>.md`，并在回复里给出 `decide.sh` 命令。
   你也可以手动写一行（或运行 `bash .agents/upstream-watch/bin/decide.sh lucide 1.81.0 apply "同意"`）：
   ```
   - 2026-11-20 | mygo | v0.10.0 | apply | 升级并接入 KeepRunning
   ```
3. `decisions.md` 一改动，launchd `WatchPaths` 会 debounce 后调用
   `apply-on-decision.sh`；它带锁调用 `apply.sh`，再调用 `merge.sh`。
4. `apply.sh` 把 apply target 归入**前端（npm）/ 后端（Go）/ 运行时（external）**三类，每类复用同一个 agent/pane；每轮在独立 worktree 与带时间戳的分支里升级、跑全量测试、提交、推送。
5. `merge.sh` 在 `.agents/upstream-watch/merge-worktree` 里把本轮 `status: ok`
   的分支合并到 `origin/main`，跑完整验证（go build/test/vet + npm ci/lint/type-check/test/build），
   全绿后推一次 `main`。冲突、验证失败、或改动包含 `.github/`、`data/`、`go/build/`、`.env*` 时拒绝推送。

**主工作区只做 ff-only 快进**：`sync-local-main.sh` 把本地 `main` 快进到 `origin/main`，
不做 reset/stash；有未推送提交或重叠改动时放弃，只在 `logs/local-sync.log` 里记录。
`status.sh` 会显示本地 main 与 origin/main 的领先/落后关系。

## 活动监测（独立本地线）

这是一条和依赖巡检完全独立的只读线，**不进 La Pluma 产品**：

```
每天 09:37
  └─ activity-watch.sh
       ├─ 读 MaaCore / MaaResource / ArknightsGameData 的 HEAD
       ├─ 与 activity-state.json 的 lastSeen 比较
       ├─ 检查新活动的 <CODE>-OpenOpt / <CODE>-Open / stage task
       ├─ 对照 activity/navigation.go、current.go、gamedata/seed.go
       └─ 写 reports/activity-YYYY-MM-DD.md + 通知
```

- 数据源：MaaCore `resource/tasks`、MaaResource tile/hotfix、GameData `activity_table`/`stage_table`/`zone_table`/`item_table`
- 只读：不改代码、不跑 MAA/ADB/scrcpy、不写 `decisions.md`
- 需要适配的条目用 `| activity-review |` 标记，报告里给出证据、影响文件、建议改动、验证和工作量
- 守卫：`hooks/activity-guard.cjs`，只允许写 `reports/activity-*.md` 和 `activity-state.json`
- 首轮只建基线，不把历史活动当新发现

安装/手动运行：

```bash
cp .agents/upstream-watch/bin/com.mps233.lapluma.activity-watch.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mps233.lapluma.activity-watch.plist
bash .agents/upstream-watch/bin/activity-watch.sh --dry-run
bash .agents/upstream-watch/bin/activity-watch.sh
```

## 研究探索（独立本地线）

这是主动发现新技术的第三条线，**只出提案，不自动接入**：

```
每天 10:07
  └─ research-watch.sh
       ├─ 焦点轮换：frontend → backend-maa → tooling-security
       ├─ GitHub 搜索 / npm / Go / MAA 生态
       ├─ 过滤已归档、无维护、已有依赖、已评估过的候选
       ├─ 对照 La Pluma 找具体集成点
       └─ 写 reports/research-YYYY-MM-DD.md + 通知
```

- 结论分 `adopt-candidate` / `research` / `skip`，每轮最多 5 条提案
- 只读：不安装依赖、不改代码、不写 `decisions.md`、不进入 apply/merge
- 守卫：`hooks/research-guard.cjs`，只允许写 `reports/research-*.md` 和 `research-state.json`
- `research-state.json` 记录已评估候选，避免重复提案；焦点按周轮换
- 搜索表达式必须用单引号包起来（例如 `'stars:>50'`），否则守卫会把 `>` 当成 shell 重定向

安装/手动运行：

```bash
cp .agents/upstream-watch/bin/com.mps233.lapluma.research-watch.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mps233.lapluma.research-watch.plist
bash .agents/upstream-watch/bin/research-watch.sh --dry-run
bash .agents/upstream-watch/bin/research-watch.sh
```

## 合并开关

| 配置 | 效果 |
| --- | --- |
| `autoApply: false` | 只巡检，不改代码 |
| `autoMergeToMain: false` | 改代码并推分支，但不合并 main |
| `autoMergeToMain: true` | 自动合并并推 main（会触发 Docker `latest` 发布；必须由你明确授权） |

当前 `state.json` 为 `autoApply: true`、`autoMergeToMain: true`（2026-11-27 用户明确授权每日自动合并）。
推送 main 会触发 Docker `latest` 发布，是不可撤回的对外动作；再次修改这个开关前必须重新确认。

手动模式：

```bash
bash .agents/upstream-watch/bin/merge.sh --dry-run   # 只看候选
bash .agents/upstream-watch/bin/merge.sh --no-push   # 合并 + 验证，不推送
bash .agents/upstream-watch/bin/merge.sh             # 正式合并并推送
```

## 视觉风险与回滚

```bash
# 视觉风险 target（visual-hold.json）在 merge 前需要同版本的 visual-ok
bash .agents/upstream-watch/bin/decide.sh <target> <version> V "已检查"

# 回滚：先彩排（revert + 全量验证，不推送），确认后再推
bash .agents/upstream-watch/bin/rollback.sh <sha> --dry-run
bash .agents/upstream-watch/bin/rollback.sh <sha>
bash .agents/upstream-watch/bin/rollback.sh <sha> --push

# 清理已完成 target 之前的旧 apply 行
bash .agents/upstream-watch/bin/clean-decisions.sh          # 预览
bash .agents/upstream-watch/bin/clean-decisions.sh --apply  # 写入
```

- 没有 `visual-ok` 的分支会被 `merge.sh` 跳过，`pending.sh` 会显示“需要视觉确认”和命令。
- `rollback.sh` 对 merge commit 自动用 `-m 1`；验证失败不会推送。
- `--push` 会触发 Docker `latest` 发布。

## P0 沙箱隔离（apply / merge）

- apply agent 的每条 Bash 都由 `CLAUDE_CODE_SHELL_PREFIX=bin/sandbox-prefix.sh` 自动套
  `/usr/bin/sandbox-exec`，按命令类型选 profile：
  - `npm ci/install/update`、`go get/mod` → `net`（可联网，仍禁 git/curl 进程执行）
  - `npm run test/build/lint/type-check`、`go test/vet/build` → `local`（无外网，只允许 localhost TCP/UDP）
  - `git add/commit/worktree/...` → `git-local`（可写 `.git`，禁 `config`/`hooks`/网络）
  - `git push/ls-remote` → `git-net`（可联网，允许 gh/keychain 凭据）
- `merge.sh` / `rollback.sh` 的验证命令通过 `bin/sandbox-run.sh` 套同样的 profile。
- 写入只允许 worktree、`cache/`、`/private/tmp`；`data/`、`.ssh`、`.aws`、`.gnupg`、
  gh/keychain、`.npmrc`、`.netrc`、`.git-credentials`、`.env*` 读取被拒。
- **fail closed**：sandbox-exec、profile、prefix 任一缺失，apply/merge 直接失败并通知，
  不回退到宿主机直接跑 npm/go。
- `git worktree add` 必须带 `--no-track`；`git push` 不能带 `-u`（`.git/config` 写入被禁）。
- 回归：`bash bin/sandbox-selftest.sh`。
- 旧的 `apply-frontend/backend/runtime` 未沙箱；自动化改用 `apply-sbx1-*`。
  上线后请手动关掉旧 pane，避免有人直接在旧会话里跑未沙箱命令。

## 首次使用

```bash
cd /Users/miaopasi/La-pluma
bash .agents/upstream-watch/bin/watch.sh --dry-run   # 打印将要执行的命令
bash .agents/upstream-watch/bin/watch.sh             # 真跑一次
```

## 安装 launchd（每天 09:07）

```bash
cp .agents/upstream-watch/bin/com.mps233.lapluma.upstream-watch.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mps233.lapluma.upstream-watch.plist
launchctl print gui/$(id -u)/com.mps233.lapluma.upstream-watch | grep -A3 arguments
launchctl bootout gui/$(id -u)/com.mps233.lapluma.upstream-watch       # 卸载
```

状态告警任务（每 6 小时；已在本机安装）：

```bash
cp .agents/upstream-watch/bin/com.mps233.lapluma.status-watch.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mps233.lapluma.status-watch.plist
launchctl print gui/$(id -u)/com.mps233.lapluma.status-watch | grep -A3 state
bash .agents/upstream-watch/bin/status-watch.sh --dry-run   # 预览是否告警
```

## 在 herdr 里看什么

巡检固定使用 `La-pluma` workspace 里的 `Upstream Watch` tab。
tab 和 agent 都常驻，每轮任务复用同一个 pane，完整对话可直接回看：

```bash
herdr tab list --workspace w4 | jq -r '.result.tabs[] | select(.label=="Upstream Watch")'
herdr agent list | jq -r '.result.agents[] | select(.name=="upstream-watch")'
herdr agent read upstream-watch --source recent-unwrapped --lines 200
```

## 只读/沙箱保证（P0 加固后）

四个守卫共用 `hooks/lib/guard-core.cjs`，并通过 `hooks/run-guard.sh` fail-closed 挂载：
守卫缺失、Node 崩溃或输出为空都会 deny，不存在“没有 hook 决定就放行”的路径。

- 读：只允许仓库内路径；`data/`、`.env*`、`secret.key` 永远拒绝；`~` 和 `..` 直接拒绝。
- 写：
  - 巡检只写 `reports/YYYY-MM-DD-<分组>.md` 和 `reports/decisions-proposed-*.md`；
    不写 `state.json`、`decisions.md`、`apply-*.json`。
  - 实施只写指定 worktree 与 `reports/*-applied-*.md` / `reports/apply-<批次>-<时间戳>.json`；
    worktree 内的 `.github/`、`data/`、`.env*`、`go/Dockerfile`、`docker-compose.yml` 拒绝。
  - 活动/研究只写自己的报告与 state。
- Bash：
  - 一次只能跑一条简单命令；`;`、`&&`、`||`、`|`、`&`、重定向、`$()`、反引号、
    `{ }`、`( )` 和环境变量赋值一律拒绝（测试用的
    `NODE_OPTIONS=--no-experimental-webstorage` 除外）。
  - 每个命令有显式 flag 白名单；`git --output`、`rg --pre`、`gh -XPOST/-f/-F`、
    `git push ...:main`、`--force-with-lease` 等危险形式不在白名单。
  - 实施写操作必须显式带 `git -C <worktree>`、`npm --prefix <worktree>/client`、
    `go -C <worktree>/go`；没有 worktree 路径的写操作拒绝。
- `git push` 只接受 `origin` 的 `upstream-watch/<name>`，refspec 的远端必须是同一个分支；
  多 refspec、`+`、`:` 到 main、force 一律拒绝。
- 不加载 WebFetch/WebSearch（活动/研究另有域名白名单）。
- 回归测试：`node hooks/selftest.cjs`。

**剩余风险**：apply/merge 的 npm/go 子进程现在被 sandbox-exec 限制（写入仅 worktree/cache/tmp，
`data/`、`~/.ssh` 等不可读，test/build 无外网）；但 sandbox-exec 已弃用，`net`/`git-net`
仍有出网，npm/go/git 客户端本身仍可能被投毒，读范围基本放行，且没有 CPU/内存配额；
merge 的 Docker build 和最终 git push 仍是宿主 trusted 路径。`autoMergeToMain=true`
（用户明确授权）下，通过验证的升级仍会自动发布到 main。Docker/VM 隔离可作为后续硬化。

## 成本

单轮约 $0.1–0.5（Sonnet 级）。脚本传 `--max-budget-usd 2` 作为硬上限。

## 维护

- 新增监控目标：`watchlist.md`（说明与关注点）、`targets.json`（生态/包名）、
  `groups.json`（分到哪一组）、`state.json`（installed 基线）四处都要登记。
- 调整频率：改 plist 的 `StartCalendarInterval`；`status.sh` 会显示当前计划。
- 停用：`launchctl bootout ...`；或把 `state.json` 的 `enabled` 改成 `false`
  （watch/apply/merge/activity/research 都会检查它）。
- 人工裁决：`bash bin/decide.sh <target> <Y|N|W|M|V> "理由"`；版本可省略。
- 视觉风险：`bash bin/decide.sh <target> <version> V "已检查"` 放行 merge。
- 回滚：`bash bin/rollback.sh <sha> --dry-run` / `--push`。
- 空间回收：`bash bin/gc.sh`（预览）/ `bash bin/gc.sh --apply`；daily 每天自动 `--days 1`。
  只删除 HEAD 已进入 origin/main 的 worktree，未合并的永远保留；远程分支不删。
- 状态告警：`bash bin/status-watch.sh --dry-run` 预览；daily 末尾和每 6 小时的 launchd 任务都会跑，
  同一状态不会重复通知，恢复时发一次“已恢复”。
- 清理旧 apply 行：`bash bin/clean-decisions.sh [--apply]`。
- 日常检查：`bash bin/status.sh`；只看待办用 `bash bin/pending.sh`。
- 测试通知：`bash bin/notify.sh "测试" --body "通知链路"`。
- 守卫回归：`cd /Users/miaopasi/La-pluma && node .agents/upstream-watch/hooks/selftest.cjs`。
- 沙箱回归：`bash .agents/upstream-watch/bin/sandbox-selftest.sh`。
- 操作脚本回归：`bash .agents/upstream-watch/bin/selftest.sh`。
- 回滚：P0 改动前的 hooks/bin/settings/prompts 在 `backups/2026-11-26-p0/`（本机备份，不进 git）。
