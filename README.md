# Upstream Watch

独立的上游依赖与网页监控工具。它按项目 profile 运行，检查 npm / Go / GitHub 等上游变化，
生成 Markdown 报告，并在授权后实施、验证、合并；也可以监控任意公网网页的内容变化。

不绑定某个项目：仓库在 `~/Projects/upstream-watch`，项目配置在
`~/.config/upstream-watch/projects/<slug>/project.json`，运行数据在
`~/.local/state/upstream-watch/<slug>`。

## 快速开始

```bash
cd ~/Projects/upstream-watch

bin/uw -p la-pluma status          # 当前状态、待办、调度、磁盘
bin/uw -p la-pluma pending         # 待决定 / 待实施 / 待合并
bin/uw -p la-pluma dashboard       # 本地面板 http://127.0.0.1:8790/
bin/uw -p la-pluma doctor          # profile、工具链、沙箱检查
```

`-p` 可省略，默认读取 `~/.config/upstream-watch/config.json` 的 `defaultProject`。

## 面板

`bin/uw -p <slug> dashboard [--port 8790] [--no-open]`

- 只绑定 `127.0.0.1`，不暴露到局域网。
- 总览：最近巡检/实施/合并、待办数量、launchd 状态。
- Targets：所有监控目标、分组、生态、已安装 → 最新、当前裁决。
- 网页源：添加、启用/停用、立即检查、查看变化报告、删除。
- 运行：最近运行状态与实施记录。
- 报告：浏览 `reports/` 下的 Markdown。
- POST 接口要求 `X-UW-Dashboard: 1`；带 `Origin` 时必须是同源，没有 CORS。

## 网页监控

网页源保存在 `<runtime>/web-sources.json`，状态在 `web-state.json`，变化报告写到
`reports/web-<时间>-<slug>.md`。可以在面板添加，也可以用命令行：

```bash
bin/uw -p la-pluma web list
bin/uw -p la-pluma web add --json '{"name":"PRTS 公告","url":"https://prts.wiki/","selector":".post-title","mode":"change","intervalMinutes":60}'
bin/uw -p la-pluma web check --force
bin/uw -p la-pluma web remove --slug prts
```

- `mode=change`：正文变化即报告。
- `mode=keyword`：关键词出现/消失时报告，需要 `keyword`。
- `selector` 支持 `tag`、`.class`、`#id` 及其组合；不支持空格后代、属性和伪类。留空表示整页。
- 只抓取 `http(s)` 公网地址；拒绝私有/回环/链路本地/CGNAT 等非全局地址，限制 5 次重定向和 2MB 响应。
- 抓取是服务端行为，不是浏览器；需要登录、JS 渲染或验证码的页面不支持。
- `modules.web.enabled` 控制 daily 是否自动检查；面板的“立即检查”不受该开关限制。

## 日常流程

```bash
bin/uw -p la-pluma status
bin/uw -p la-pluma pending
bin/watch.sh                        # 单轮巡检（也可以从面板触发）
bin/daily.sh                        # 完整日流水线：巡检 → 分类 → 实施 → 合并 → 网页/GC/告警
bin/uw -p la-pluma render           # 重新生成 sandbox/settings/launchd
bin/uw -p la-pluma launchd install  # 安装/更新 launchd 任务
```

直接运行 `bin/watch.sh` / `bin/daily.sh` 时，用 `UPSTREAM_WATCH_PROJECT=<slug>` 选择 profile；
`bin/uw -p` 只对它自己分发的子命令生效。

面板里的“立即巡检”会启动完整 watch，产生 agent 费用；会先弹出确认。

## 配置

profile 字段：

- `projectRoot` / `runtimeRoot`
- `git.remote` / `baseBranch` / `branchPrefix` / `syncLocalMain` / `protectedPaths`
- `targets` / `groups` / `installedSources` / `packageManagers`
- `verify.merge[]`（name/profile/cmd/env）
- `policy.searchRoots` / `sensitivePaths` / `denyAutoApply` / `visualHold` / `web`
- `modules.*.enabled`（watch/apply/merge/activity/research/statusWatch/gc/rollback/web）
- `launchd.labelPrefix` / `jobs` / `labelSuffixes`
- `notifications.titlePrefix` / `activityTitle` / `channels`
- `budgets.<module>.maxTurns` / `maxBudgetUsd`

示例：`profiles/examples/la-pluma.json`；schema：`schema/project.schema.json`。

仓库根的 `targets.json`、`groups.json`、`visual-hold.json`、`prompt.md`、`watchlist.md` 是迁移前遗留，
不参与运行时；targets/groups/visual-hold 每次由 profile 重新生成到 runtime，prompt 固定使用 `prompts/*.md`。

## 安全边界

- 巡检 agent 只读；实施 agent 的写操作绑定到本轮 `apply-slots/` 声明的 worktree，推送限定 `branchPrefix`。
- apply 的 Bash 与 merge/rollback 的验证走 Seatbelt 沙箱；watch/activity/research 的 Bash 由 PreToolUse guard 约束，不套 OS 沙箱。
- 守卫回归：`node hooks/selftest.cjs`、`node tests/containment-probe.js`
- 操作脚本：`bash bin/selftest.sh`、`bash bin/script-selftest.sh`；沙箱：`bash bin/sandbox-selftest.sh`
- 面板/网页：`python3 -m unittest tests.test_web_dashboard -v`

## 迁移状态

La Pluma 已于 2026-11-27 完成 cutover，旧调度和旧目录已移除；详见 `MIGRATION.md`。
