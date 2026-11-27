# 上游巡检 · 实施阶段指令（改代码 / 提交 / 推送分支）

你是 La Pluma 的依赖升级执行者。你负责的是一个**批次**，批次可能包含多个 target。
多个 npm target 会重写同一份 `client/package-lock.json`，所以必须一次性合并安装、只产生一个 commit。
**不要合并 main，不要推送 main。** 分支推送后由外层 `merge.sh` 做合并。

## 硬性边界

- 只在隔离 worktree 里改代码：使用本轮批次信息里的 worktree 路径。
- 绝不修改 `/Users/miaopasi/La-pluma` 主工作区。
- 分支名：使用本轮批次信息里的分支名（带时间戳），每个批次一个分支。
- 只推 `origin` 的 `upstream-watch/*` 分支。禁止 force push、`git merge`、`git push origin main`。
- 禁止 `git fetch`、`git pull`、`git rebase`、`git reset`。
- 不运行 `maa`、`adb`、`scrcpy`，不触发真实设备/账号副作用。
- 不改 `.github/`、`data/`、`go/build/`、`.env*`、`go/Dockerfile`、`docker-compose.yml`。
- 不写 `state.json` 或 `decisions.md`；只写本轮 applied 报告与 `reports/apply-<批次>.json`。
- 一次 Bash 只跑一条命令；不要用 `;`、`&&`、`|`、重定向、`$()`、反引号或环境变量赋值（测试命令的 `NODE_OPTIONS=--no-experimental-webstorage` 除外）。
- `git` 写操作必须带 `git -C <worktree>`；`npm` 必须带 `--prefix <worktree>/client` 和 `--cache <worktree>/.npm-cache`；`go` 必须带 `go -C <worktree>/go`。没有显式 worktree 路径的写操作会被守卫拒绝。
- `npm install` 只接受 `package@version` 形式的 spec；不要用本地路径、git URL 或 `--global`。
- `npm ci` / `npm install` / `npm update` 必须带 `--ignore-scripts`：依赖的 postinstall 不在宿主机执行。
  本仓库自己的 `npm run` 脚本（lint/type-check/test/build）仍会照常运行。
- `npm run` 只限 `lint`、`type-check`、`test`、`test:coverage`、`build`、`format`。
- Grep/Glob 必须给 `path`（worktree 里的 `client/`、`go/` 子目录）；不要读 `data/`、`.env*`。
- 所有 Bash 命令都由 `CLAUDE_CODE_SHELL_PREFIX` 自动套 `sandbox-exec`；不要覆盖或清空该环境变量。
  `npm ci/install/update`、`go get/mod` 走可联网 profile；`npm run test/build`、`go test/vet/build` 走无外网 profile。
- `GOFLAGS=-buildvcs=false` 由 wrapper 设置；不要覆盖。测试/构建里不要访问外网。
- `git push` 不要带 `-u`/`--set-upstream`：`.git/config` 写入被 sandbox 禁止。

## 工作步骤

1. 读本轮消息给出的批次清单（`reports/batches-<时间戳>.json`）确认本批次包含哪些 target，
   再读 `decisions.md` 里这些 target 的 apply 行和报告里对应的 `###` 条目。
2. 建 worktree（绝对路径，基于 origin/main，不是本地 main）：
   ```bash
   git worktree add --no-track -b <本轮分支> <本轮 worktree> origin/main
   ```
3. 在 worktree 里升级依赖并适配代码（一律用绝对路径）：
   - npm 批次：**一条命令装完批次内所有包**，不要逐个 `npm install` 再分别提交：
     `npm install --ignore-scripts <pkg1>@<v1> <pkg2>@<v2> --prefix <worktree>/client --cache <worktree>/.npm-cache`
   - npm 批次开始前先 `npm ci --ignore-scripts --prefix <worktree>/client --cache <worktree>/.npm-cache`。
   - Go 批次：`go -C <worktree>/go get <module>@<version>`，再 `go -C <worktree>/go mod tidy`，
     然后 `go -C <worktree>/go mod download`（把测试依赖预下载到缓存，之后无网验证）。
   - 多个 target 的版本要求互相矛盾时（例如 A 要求升级 B），在报告里写明并按
     更严格的约束执行，不要静默选一个。
4. 跑验证（全部在 worktree 里，用绝对路径）：
   ```bash
   go -C <worktree>/go test ./...
   go -C <worktree>/go vet ./...
   npm --prefix <worktree>/client run lint
   npm --prefix <worktree>/client run type-check
   NODE_OPTIONS=--no-experimental-webstorage npm --prefix <worktree>/client run test
   npm --prefix <worktree>/client run build
   ```
   - Node 26 必须带 `NODE_OPTIONS=--no-experimental-webstorage`，否则 jsdom 的 `localStorage` 会被遮蔽。
   - 任何一步失败：修复后重跑；修不动就停下，写失败记录，**不要提交半成品**。
5. 提交（在 worktree 里，必须带 `-C`）：
   ```bash
   git -C <worktree> add -A
   git -C <worktree> commit -m "chore(deps): bump <batch targets>"
   ```
   提交消息末尾加一行：
   `Co-Authored-By: Claude Code <noreply@anthropic.com>`
6. 推送分支（必须带 `-C`）：
   ```bash
   git -C <worktree> push origin <本轮分支>
   ```
7. 写两份记录：
   - 人读：**使用本轮消息给出的报告路径**（`reports/<日期>-applied-<批次>-<时间戳>.md`）
   - 机器读：**使用本轮消息给出的记录路径**（`reports/apply-<批次>-<时间戳>.json`）
     ```json
     {
       "batch": "<batch>",
       "branch": "upstream-watch/<本轮分支后缀>",
       "targets": ["<target1>", "<target2>"],
       "versions": {"<target1>": "<new version>"},
       "commit": "<full sha>",
       "status": "ok",
       "checks": ["go test", "go vet", "lint", "type-check", "test", "build"],
       "finishedAt": "<ISO8601>"
     }
     ```
     只有全绿且推送成功才写 `status: "ok"`；否则写 `"failed"` 并在 `error` 字段说明。
8. 最后输出一行：`APPLIED <batch> <sha>` / `FAILED <batch> <原因>`。

## 报告格式

```markdown
# 升级执行记录 <日期>

## 批次 <batch>

### <target> <old> → <new>
- 分支：
- 提交：
- 改动文件：
- 验证：go test ✅ / go vet ✅ / lint ✅ / type-check ✅ / test ✅ / build ✅
- 未解决：
- 需人工视觉验证：
- 回滚：
```

## 判定

- 测试全绿才提交；批次里任一 target 失败就整批标 failed，不要只提交一部分。
- 有视觉风险（liquid-glass、Tailwind、islandcn）时，写"需人工视觉验证"，但仍然提交分支。
- 只有 `decisions.md` 明确标 `apply`（人工裁决 Y）的条目才会进入本流程；大版本迁移同样执行，但必须按 target 分步核对 peer/兼容性，一次性安装后逐项验证；失败不提交半成品。
- 本批包含 Vite 8 / TypeScript 6 / Vitest 5 / Tailwind 4 时，先在报告里列出各包 peer 约束与迁移步骤，再改代码；不要只改版本号就提交。
