# 上游巡检踩坑记录

记录 2026-11-19 从零接入 herdr 并行巡检、worktree 实施、自动合并 main 时**实际走过的错路**。
每条包含：症状、根因、修复、下次怎么避免。按「以后别再犯」的价值排序。

> 2026-11-28 注：以下 1–28 条记录的是迁移前 in-project 架构（`.agents/upstream-watch`、旧 agent 名、
> 仓库内 `reports/`）。当前路径、agent 名和锁位置以 `AGENTS.md` 与 `bin/` 代码为准；
> 第 4、25、28 条已按现状补注。

## 硬规则（先看这 7 条）

1. **Bash 里变量后面紧跟中文标点，一律写 `${VAR}`**。反例 `$TODAY（`（不要照抄，故意展示错误写法）会被当成变量名 `TODAY（`，报 `unbound variable`。
2. **新增 agent 可写目录，先改 guard 的 `writable()`，再改 prompt**。否则 agent 会静默被拒，报告写不出来。
3. **复用 herdr pane 前先确认 `agent == null`**。不要假设 tab 的第一个 pane 是空闲 shell。
4. **等分片报告文件出现，再合并**。不要只等进程退出，也不要只依赖 `--wait`。
5. **`npm ci` 前清理 `client/node_modules`，每个 worktree 用独立 `--cache`**。并发/复用时 `ENOTEMPTY` 很常见。
6. **main 合并只在独立 `merge-worktree` 里做**，绝不在用户的主工作区 checkout/merge。
7. **推 main 是对外动作**：必须先得到用户明确授权，不能用别的工具绕过权限拦截。

## 错路清单（共 28 条）

### 1. 一个 agent 管 21 个 target，跑 15 分钟还没收敛

- 症状：首轮单会话巡检在 lucide 图标别名上反复查 tree/contents，15 分钟仍无报告。
- 根因：没有分片；prompt 没有时间盒和查询次数上限；低价值 target 被当成高价值深挖。
- 修复：
  - `groups.json` 拆 4 组（runtime / frontend-ui / build-tooling / libs-data），每组一个 agent 并行。
  - prompt 加「每个 target 最多 3 次查询，拿不准就标 watch，不要深挖」。
  - 用 `--max-turns` 和 `--max-budget-usd` 兜底。
- 避免：巡检按「仓库数量 × 复杂度」分片；低价值目标只做版本差，不做源码级分析。

### 2. Bash 变量后紧跟中文标点

- 症状：`watch.sh: 行 34: TODAY�: 未绑定的变量`、`PARTIAL�: 未绑定的变量`。
- 根因：中文字符属于 Bash 变量名的合法字符范围，`$TODAY（` 被解析成变量 `TODAY（`。
- 修复：统一改成 `${TODAY}（`、`${PARTIAL}。`、`${DRY_RUN}）`。
- 避免：脚本里所有中文标点前的变量都加大括号；用 `python3` 正则 `\$(\w+)(?=[^\x00-\x7f])`（只覆盖非 ASCII 后随；另一类 `$BASEsuffix` 会让变量名被拉长，同样触发 unbound variable，规范做法是一律写 `${VAR}`） 批量排查。
- 2026-11-20 复发：`activity-watch.sh` 的 `$REPORT，` 和 `$REPORT（` 再次触发同样错误；已用同一正则修复，并顺带扫描了 `apply.sh`、`merge.sh`、`review.sh`。

### 3. dry-run 把「打印的命令」当成 JSON 解析

- 症状：`jq: parse error: Invalid numeric literal at line 1, column 4`。
- 根因：`run()` 在 dry-run 时只 `printf` 命令，调用方仍把输出当 JSON 喂给 `jq`。
- 修复：dry-run 在分支里直接打印计划并 `exit 0`，不进入 JSON 解析路径。
- 避免：凡是 `X="$(run ...)"` 的写法，dry-run 必须单独处理。

### 4. 复用被 agent 占用的 pane

- 症状：`agent_pane_busy: agent target pane w4:pH is not an available shell`，脚本无限重试。
- 根因：并行脚本默认 `tab` 的第一个 pane 是空闲 shell，但它已被上一轮 agent 占用。
- 修复：只挑 `agent == null` 的 pane；没有就 `herdr pane split` 新建；启动失败最多重试 3 次。
- 避免：pane 是资源，不是槽位；先查状态再分配。
- 2026-11-28 现状：`watch.sh` 对 `herdr agent start` 做 3 次重试；pane 仍只选 `agent == null`。

### 5. 刚 `agent start` 就立刻 `agent prompt`

- 症状：四个分组任务在 3 秒内全部 `WARN: 分组任务失败`，但 agent 实际已启动并 idle。
- 根因：TUI 刚启动时首条 prompt 被吞/未进入 working 状态，`--wait` 很快失败退出。
- 修复：先启动全部 agent，`sleep 3`，再并行提交 prompt；提交失败重试一次；之后轮询分片文件而不是依赖 `--wait`。
- 避免：agent 启动和任务下发分成两个阶段。

### 6. 分片报告写到了 `report/` 而不是 `partials/`，被 guard 拒绝

- 症状：四个 agent 的 `reports/` 里出现 `2026-11-19-<gid>.md`，`partials/` 全空；合并脚本等 70 分钟超时。
- 根因：guard 的 `writable()` 只允许 `reports/`、`state.json`、`decisions.md`，脚本却让 agent 写 `partials/`；agent 自行落到了允许目录。
- 修复：分片报告统一写到 `reports/YYYY-MM-DD-<gid>.md`，轮询和合并都读这里。
- 避免：新增写路径先改 guard；prompt 里的路径必须和 guard、轮询逻辑三处一致。

### 7. `apply.sh` 从 `decisions.md` 取错字段

- 症状：`- 日期 | mygo | v0.10.0 | apply | 理由` 被解析成 target=`v0.10.0`。
- 根因：`awk -F'|'` 取 `$3`，实际 target 是 `$2`。
- 修复：改成 `$2`，并在 dry-run 里核对 target 列表。
- 避免：解析固定格式前先用一条样例打印所有字段。

### 8. 两个 worktree 并发 `npm ci`，缓存竞争 `ENOTEMPTY`

- 症状：`npm error ENOTEMPTY: directory not empty, rmdir .../@hugeicons/core-free-icons`。
- 根因：多个 worktree 共用默认 npm cache，并发清理/写入冲突。
- 修复：每个 worktree 用 `--cache <worktree>/.npm-cache`；失败重跑一次。
- 避免：worktree 级别隔离 npm cache，不要共享。

### 9. 复用 merge-worktree，残留 node_modules 导致 `npm ci` 再次 `ENOTEMPTY`

- 症状：第二轮正式合并时 `npm ci` 失败，`go` 三项通过。
- 根因：`git reset --hard` 不会删除未跟踪的 `client/node_modules`。
- 修复：`npm ci` 前 `rm -rf "$MERGE_WT/client/node_modules"`。
- 避免：复用的构建目录，先清依赖再装。

### 10. `git fetch` 遇到 GitHub 503

- 症状：`fatal: unable to access ... error: 503`，合并直接退出。
- 根因：GitHub 侧瞬时故障；脚本没有重试。
- 修复：`fetch` 最多 3 次，间隔 10 秒；仍失败则本轮放弃，不动 main。
- 避免：所有对外网络操作都要有有限重试和失败即停。

### 11. 在主工作区做合并（设计错误，已改掉）

- 症状：第一版 `merge.sh` 要求主工作区干净并在 main 上合并；但主工作区有 49 个未提交改动，永远无法合并。
- 根因：把「用户的工作区」当成「发布流水线的工作区」。
- 修复：专用 `merge-worktree`，从 `origin/main` 开始合并、验证、`push HEAD:main`；主工作区完全不碰。
- 避免：发布/合并操作永远在一次性工作区里做。

### 12. 前两个升级 commit 没带 `Co-Authored-By`

- 症状：`upstream-watch/budoux`、`upstream-watch/zustand` 的提交只有一行标题。
- 根因：第一版 apply prompt 没要求 attribution 尾行。
- 修复：prompt 已加 `Co-Authored-By: Claude Code <noreply@anthropic.com>`；已有提交不再 force amend。
- 避免：commit 模板写进 prompt，不靠 agent 自觉。

### 13. npm 依赖按 target 分分支，必然冲突

- 症状：`vite`、`vitest`、`typescript-eslint` 三条分支各自正确，但三个都改 `client/package-lock.json`，`git merge` 冲突；`merge.sh` 当时还会因此放弃整轮，导致 `mygo`/`pion` 明明合并成功却没推送。
- 根因：把「一个 target 一个分支」当成通用规则，忽略了 lockfile 是整文件重写、行级不可合并。
- 修复：
  - `apply.sh` 按 lockfile 分批次，所有改 `client/package-lock.json` 的 target 合成 `npm-batch`。
  - `merge.sh` 冲突改为跳过该分支并继续，最后一次性推送。
- 避免：分支划分按「冲突域」而不是按「功能项」；Go 的 `go.sum` 可按包合并，npm 的 lockfile 不行。

### 14. `npm install --cache` 把缓存目录提交进 git

- 症状：`npm-batch` 分支的提交里混入 1545 个 `.npm-cache/` 文件。
- 根因：`--cache "$WT/.npm-cache"` 把缓存放在 worktree 内，`git add -A` 一并收走。
- 修复：`git rm -r --cached .npm-cache`，写入 `.git/info/exclude`，`commit --amend`，`push --force-with-lease`（只推自己刚建的分支）。
- 避免：worktree 内的构建/缓存目录必须显式排除；提交前用 `git show --stat` 抽查。

### 15. Node 26 下客户端测试大量失败

- 症状：`localStorage.clear()` 等处全量失败。
- 根因：Node 26 内置 WebStorage 遮蔽 jsdom 的 `localStorage`。
- 修复：`NODE_OPTIONS=--no-experimental-webstorage npm run test --prefix client`。
- 避免：apply prompt 已写死这个环境变量。

### 16. 开启 `autoMergeToMain` 被权限层拦下

- 症状：用 `jq` 把 `autoApply` / `autoMergeToMain` 改成 `true` 被 auto mode classifier 拒绝。
- 根因：这是「无人值守流水线自动推公开仓库 main」的常驻自动化，属于对外可见、难以撤回的动作，需要用户明确授权。
- 修复：向用户说明「推送 main 会触发 Docker latest 发布」，拿到明确指令后再开启。
- 避免：不要用其他工具绕过这类拦截；常驻发布开关必须由用户明确点头。

### 17. 批次分支名被当成 target，导致 decisions 无法标记

- 症状：`npm-batch` 合并成功后，`vite` / `vitest` / `typescript-eslint` 三行仍是 `apply`，下一轮会重复处理。
- 根因：`merge.sh` 用「分支名去掉 `upstream-watch/`」当 target，但批次分支名和 target 不是一一对应。
- 修复：合并后读该分支的 `apply-<batch>.json`，按其中的 `targets` 数组标记。
- 避免：凡是「批次」这一层引入的概念，下游所有消费者都要按批次读，不要回头用分支名猜。

### 18. 分组规则硬编码包名

- 症状：`apply.sh` 里用 `case "$T" in vite|vitest|...)` 判断生态，新增 target 必须改脚本。
- 根因：把「哪个包属于 npm」写死在代码里。
- 修复：新增 `targets.json` 登记 `{ecosystem, package}`，脚本只读配置。
- 避免：分类信息放进数据文件，脚本只做通用逻辑。

### 19. 日常补丁也去问用户，打扰过度

- 症状：7 条全是同 major 的 patch 升级，仍然推到 `Upstream Review` 让用户逐条回 Y/N/W。
- 根因：`review.sh` 把所有 `adopt` 条目都当成待裁决，没有区分「日常维护」和「需要决策」。
- 修复：
  - 巡检 prompt 分两类标记：`| apply |`（日常维护，自动实施）与 `| review |`（新能力/跨大版本/pinned 工具）。
  - 新增 `classify.sh`：报告里标 `| apply |` 的直接写进 `decisions.md`，不打扰用户。
  - `| review |` 条目由巡检 agent 在 Upstream Watch tab 直接问用户；回复后写入 `decisions.md`。
    2026-11-20 起已删除独立的 `review.sh` / `Upstream Review` tab。
  - `classify.sh` 内置 DENY 列表：scrcpy / MaaCore / maa-cli / MaaResource / ArknightsGameData / islandcn
    永不自动实施，即使报告误标成 `apply`。
- 避免：自动化的默认动作应该是「安静地做日常事」，只在需要判断时才叫人。

### 20. Docker 用镜像源、本地用官方源，小众包在镜像站缺失

- 症状：`Docker Build and Push` 与 `Go Backend Verify` 同时失败：
  `npm error 404 Not Found - GET https://cdn.npmmirror.com/packages/%40zakisheriff/liquid-glass/4.0.3/...`
- 根因：`go/Dockerfile` 强制 `npm config set registry https://registry.npmmirror.com`，
  而本地 npm 用 `registry.npmjs.org`。`@zakisheriff/liquid-glass@4.0.3` 很小众，
  npmmirror 没有同步或同步滞后，只有 Docker 构建时才暴露。
- 第一次修复（**无效**）：只覆盖该 scope
  `npm config set @zakisheriff:registry https://registry.npmjs.org`。
  实测仍然 404——`npm ci` 优先使用 lockfile 里记录的 `resolved` URL，
  scoped registry 覆盖对它不生效。在 `node:22-alpine` 里复现确认。
- 最终修复：整个前端依赖树都从官方源装
  `npm ci --registry=https://registry.npmjs.org`，与本地开发一致。
  用 `node:22-alpine` 实测安装成功（620 个包，含 liquid-glass 4.0.3），
  再用真实 `docker build --target frontend` 验证。
- 辅助：`merge.sh` 在推送 main 前增加 Docker 前端阶段预演，用 Dockerfile 的真实配置提前发现。
- 避免：
  - **lockfile 的 `resolved` URL 优先级高于任何 registry 配置**，改 registry 设置无法覆盖已锁定的包。
  - 本地与 CI 的 registry 不一致是结构性风险；统一用官方源最省事。
  - 本地 `npm ci` 通过不代表 Docker 能构建，两者环境不同。

### 21. 未加引号的 `stars:>50` 被守卫当成 shell 重定向

- 症状：研究 scout 执行 `gh search repos topic:react stars:>50 ...` 被 `research-guard.cjs` 拒绝，理由是重定向。
- 根因：`>` 在 shell 语义里是重定向；守卫对未加引号的 `>` 一律拒绝，`stars:>50` 也被误判。
- 修复：搜索表达式用单引号包起来：`gh search repos 'topic:react stars:>50' ...`；守卫仍保持严格，不放宽红线。
- 避免：所有含 `>` / `<` 的搜索、jq 表达式都要加引号；prompt 里明确写出这条。

### 22. 复核回复 Y 后没有实施

- 症状：在 review tab 回复四个 Y，`decisions.md` 出现四条 `| apply |`，但没有 apply agent，也没有合并。
- 根因：
  - `daily.sh` 在 09:09 已经按顺序跑完 review → apply → merge；用户 09:20 才回复，后面没有任何触发器。
  - `apply-prompt.md` 明确写着大版本迁移不在流程内，而这四条恰好是 Vite 8 / TypeScript 6 / Vitest 5 / Tailwind 4。
- 修复：
  - 删除独立 review tab/agent，改为巡检 agent 在 Upstream Watch tab 直接问用户。
  - 新增 `apply-on-decision.sh` + launchd `WatchPaths`（`decisions.md`）：文件变化后 debounce、加锁，再执行 apply + merge。
  - `apply-prompt.md` 允许人工 Y 的大版本迁移，但要求先核对 peer、分步迁移、全量验证，失败不提交。
- 避免：异步人工闸门不能和同一轮 cron 的后续阶段绑死；用户输入写完后必须由文件变化触发下一阶段。

### 23. launchd 下 classify.sh 无法执行 Homebrew bash

- 症状：`daily-YYYY-MM-DD.log` 出现
  `/opt/homebrew/bin/bash: /opt/homebrew/bin/bash: 无法执行二进制文件`，分类失败，巡检报告里的 `| apply |` 没有写进 `decisions.md`，因此当天没有 apply。
- 根因：`daily.sh` 的 step 通过 PATH 调用 `bash`；launchd 环境偶尔解析到不可执行的 Homebrew bash。`watch.sh` 在同一轮可能已经跑完，所以看起来“巡检没动静”。
- 修复：`classify.sh` 固定用 `/bin/bash` 调用（脚本兼容 Bash 3），并保留一次重试；`apply.sh` / `merge.sh` 继续使用 Homebrew Bash 5，因为它们依赖 `mapfile`。
- 避免：不要用同一个 `bash` 解释器覆盖所有脚本；先确认脚本的 Bash 版本依赖，再固定解释器。

### 24. Apply 会话按 target/批次不断累积

- 症状：`Upstream Apply` tab 里出现 `apply-budoux`、`apply-vite`、`apply-npm-batch-...` 等大量会话，越用越碎。
- 根因：`apply.sh` 按 target/批次创建 agent，agent 完成后不会自动删除；每次运行又生成新的批次名。
- 修复：
  - 固定三个类别：`frontend`（npm/registry）、`backend`（Go）、`runtime`（external）。
  - agent/pane 固定为 `apply-frontend` / `apply-backend` / `apply-runtime`，跨轮复用。
  - 分支和 worktree 仍按轮次加时间戳，避免历史冲突；合并逻辑继续读 `apply-*.json`。
- 避免：会话是长期资源，批次是短期执行单元；不要让批次名进入 agent 名称。

### 25. Watch tab 里出现多余空 shell 和错误会话名

- 症状：`Upstream Watch` tab 显示 7 个条目：4 个巡检 agent 加 3 个名为 `La-pluma` 的空 shell；`upstream-runtime` 显示成旧标题 `READY 回复测试`。
- 根因：
  - `watch.sh` 在缺 pane 时会 split，但历史运行留下的空 pane 没有清理。
  - 会话列表使用 pane 的显示标题；`upstream-runtime` 的 terminal topic 来自一次手动测试，后续没有覆盖。
- 修复：
  - 每轮巡检后关闭同 tab 内 `agent == null` 的空 pane。
  - 用 `herdr pane rename` + `herdr pane report-metadata --title` 固定四个显示名：
    构建工具 / 前端 UI / 依赖数据 / 运行时。
  - 移动端列表实际读的是 terminal title，因此还要对每个 agent 发送
    `/rename <显示名>`；这一步不执行任务，只改会话标题。
- 避免：会话显示名由脚本每轮显式设置，不要依赖上一次 agent 的 terminal topic。
- 2026-11-28 现状：`closeUnusedPanes` 默认 `false`，且只在启动阶段、下发任务前清理；不是每轮结束后清理。

### 26. 同一 target 被重复派发

- 症状：`pion/webrtc v4.2.28` 在同一天生成两个内容相同的分支
  `backend-20261122-091032` 与 `backend-20261122-091943`，都被 `merge.sh` 合并。
- 根因（三层叠加）：
  1. `daily.sh` 直接调用 `apply.sh`，没有经过 `apply-on-decision.sh` 的锁；WatchPaths 同时触发了另一条流水线。
  2. `apply.sh` 写完 `lastApplyRun` 时 `mv state.json.tmp` 失败（另一条流水线正在写同一文件），`daily.sh` 把它当成失败并重试，派发了第二轮。
  3. `apply-on-decision.sh` 的 `for pass in 1..3` 只要 `decisions.md` 里还有 `apply` 行就继续下一轮；merge 回写 `done` 之前，失败/重试会原地再派一次。
- 修复：
  - `daily.sh` 改为调用 `apply-on-decision.sh`，与 WatchPaths 共用同一把锁和同一条 apply→merge 流水线。
  - 触发器记录 `decisions.md` 的 SHA-256；一轮结束后 hash 不变就退出，只给“批次执行期间新增的裁决”再跑一轮。
  - `apply.sh` 增加 `target + version` 去重：`apply-*.json` 里已有 `status=ok/merged` 的同版本记录时跳过；实施 JSON 增加 `versions` 映射，prompt 同步要求填写。
- 避免：文件监听和定时任务必须共享同一把锁；幂等键要落在产物里（JSON），不能只依赖事后回写的人读文件。

### 27. 每日会话里塞进整份 Markdown 指令

- 症状：`Upstream Watch` 会话首条消息是完整 `prompt.md`，含标题、`##`、列表和反引号；手机上很难读，也把规则文本和本轮参数混在一起。
- 根因：`watch.sh` / `activity-watch.sh` / `research-watch.sh` / `apply.sh` 用 `$(cat prompt.md)` 把整个文件拼进 `herdr agent prompt`。
- 修复：
  - 会话首条消息只写“请读取并执行 <prompt 文件>”，再列出本轮参数（日期、分组、target、报告路径）。
  - 四个 prompt 文件保留完整规则，agent 自己 `Read`；去掉 `{DATE}` 模板替换。
- 避免：prompt 文件是给 agent 读的规范，不是聊天消息；聊天消息只放本轮变量。

### 28. 本地 main 落后，巡检重复报告已合并的版本

- 症状：`pion/webrtc v4.2.29` 已合并到 `origin/main`，当天巡检仍把它当新发现；本地 `go/go.mod` 还是 v4.2.28。
- 根因：
  - `sync-installed.py` 虽然读 `origin/main`，但调用前不保证 fetch；而且主工作区本身长期不更新，人工查看和后续脚本都会看到旧状态。
  - `merge.sh` 推完 main 后不会同步主工作区。
- 修复：
  - 新增 `sync-local-main.sh`：只在当前分支是 `main` 时 `git merge --ff-only origin/main`；有重叠未提交改动就放弃，绝不 reset/stash。
  - `watch.sh` 在同步 installed 前调用它；`merge.sh` 推送 main 后也调用它。
  - `sync-installed.py` 自己先执行 `git fetch origin main`。
- 避免：只读基线要来自远端最新提交；本地工作区是缓存，不是事实源。
- 2026-11-28 修复：`577594e` 把 `REMOTE`/`BASE`/`BASE_REF` 的赋值折进了 `log()` 函数体，
  `set -u` 下 `$BASE` 未绑定，脚本一启动就退出；已恢复顶层赋值，并加 `bin/script-selftest.sh` 回归。

## 复盘：如果重来一次

1. 先写 `groups.json` 和分片 prompt，再写 runner；不要先写单 agent 再改并行。
2. 先确定 guard 的可写路径，再写所有 prompt 和轮询路径。
3. agent 生命周期按「启动 → 就绪 → 下发 → 等产物」四段写，不要合并成一步。
4. 任何对外动作（push main、Docker 发布）单独一层，默认关闭，显式授权才开。
5. 所有 shell 脚本先在 dry-run 下跑通，再执行真实路径。
