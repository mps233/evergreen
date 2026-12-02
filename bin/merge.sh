#!/opt/homebrew/bin/bash
# 合并阶段：把本轮 apply 产生的 branchPrefix 分支合并到 baseBranch。
# 在专用 merge worktree 里合并与验证，完全不碰主工作区；全部通过才推 main。
#
# 设计原则：
#   - 只合并 reports/apply-*.json 中 status=ok、记录自洽、尚未合并的分支（不限于“本轮”）。
#   - 冲突分支跳过并标 conflict，继续合并其余；验证失败才整轮不推送。
#   - 全部分支合并完只推一次 baseBranch，减少触发 Docker 发布的次数。
set -euo pipefail

TODAY="$(date +%Y-%m-%d)"
STAMP="$(date +%Y-%m-%dT%H:%M:%S%z)"

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/common.sh
source "$TOOL_ROOT/bin/lib/common.sh"
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"
LOG_DIR="$UW_LOGS"
MERGE_WT="$UW_MERGE_WT"
STATE="$UW_STATE"
LOCK="$UW_LOCKS/.merge.lock"
LOG="$LOG_DIR/merge-$TODAY.log"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"


export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

DRY_RUN=0
NO_PUSH=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
[[ "${1:-}" == "--no-push" ]] && NO_PUSH=1
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

# Fail closed on an unreadable state file instead of treating it as "disabled".
require_state() {
  if [[ ! -f "$STATE" ]]; then
    log "ERROR: state.json 不存在：$STATE"
    return 1
  fi
  if ! jq -e . "$STATE" >/dev/null 2>&1; then
    log "ERROR: state.json 无法解析：$STATE"
    bash "$UW_TOOL_ROOT/bin/notify.sh" "$(uw_cfg '.notifications.titlePrefix // "upstream-watch"') 状态文件损坏" \
      --body "state.json 无法解析，流水线已停止；请检查 $STATE" --sound request || true
    return 1
  fi
  return 0
}



mkdir -p "$LOG_DIR"

if [[ $DRY_RUN -eq 0 ]]; then
  require_state || exit 1
fi
if [[ "$(jq -r '.enabled // false' "$STATE" 2>/dev/null)" != "true" && $DRY_RUN -eq 0 ]]; then
  log "已停用，退出"
  exit 0
fi

if [[ "$(jq -r '.autoMergeToMain // false' "$STATE")" != "true" && $DRY_RUN -eq 0 && $NO_PUSH -eq 0 ]]; then
  log "autoMergeToMain=false，跳过合并（dry-run 仍可查看候选）"
  exit 0
fi

if [[ $DRY_RUN -eq 0 ]]; then
  if ! mkdir "$LOCK" 2>/dev/null; then
    LOCK_MTIME="$(stat -f %m "$LOCK" 2>/dev/null || echo 0)"
    LOCK_AGE=$(( $(date +%s) - LOCK_MTIME ))
    if (( LOCK_AGE > 10800 )); then
      log "WARN: 清除超过 3 小时的合并锁"
      rmdir "$LOCK" 2>/dev/null || true
    fi
    mkdir "$LOCK" 2>/dev/null || { log "已有合并任务在运行，退出"; exit 0; }
  fi
  trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT
fi

# 收集候选：status=ok 且未 merged。
# 同一 lockfile 的 target 已在 apply 阶段合成一个批次，这里只按 branch 去重；
# 只接受本仓库的 branchPrefix 分支；带冒号、..、+ 等一律拒绝。
valid_branch() {
  [[ "$1" == "$BRANCH_PREFIX"* ]] || return 1
  [[ "$1" != *".."* ]] || return 1
  local rest="${1#"$BRANCH_PREFIX"}"
  [[ "$rest" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  return 0
}

# 优先读本轮独立记录 apply-<batch>-<stamp>.json；旧批次回退到 apply-<batch>.json。
record_for_branch() {
  local b="$1" safe batch
  safe="${b#"$BRANCH_PREFIX"}"
  if [[ -f "$WATCH_DIR/reports/apply-$safe.json" ]]; then
    printf '%s\n' "$WATCH_DIR/reports/apply-$safe.json"
    return 0
  fi
  batch="$safe"
  if [[ "$safe" =~ ^(.+)-[0-9]{8}-[0-9]{6}$ ]]; then
    batch="${BASH_REMATCH[1]}"
  fi
  printf '%s\n' "$WATCH_DIR/reports/apply-$batch.json"
}

# Mark only the exact target+version apply lines as done; older apply lines for
# the same target become superseded. Called for both newly merged and branches
# that were already on the base ref but never had decisions backfilled.
mark_decisions_done() {
python3 - "$WATCH_DIR/decisions.md" "$WATCH_DIR/reports" "$@" <<'PY'
import json, os, re, sys

path, report_dir, branches = sys.argv[1], sys.argv[2], sys.argv[3:]
targets = {}
for branch in branches:
    safe = branch.split('/', 1)[1]
    f = os.path.join(report_dir, f'apply-{safe}.json')
    if not os.path.exists(f):
        m = re.match(r'^(.*)-[0-9]{8}-[0-9]{6}$', safe)
        batch = m.group(1) if m else safe
        f = os.path.join(report_dir, f'apply-{batch}.json')
    if not os.path.exists(f):
        continue
    try:
        data = json.load(open(f, encoding='utf-8'))
    except Exception:
        continue
    versions = data.get('versions') or {}
    for t in data.get('targets') or []:
        if not t:
            continue
        targets[t] = versions.get(t) or data.get('version') or ''

if not targets:
    sys.exit(0)

lines = open(path, encoding='utf-8').read().splitlines()
out = list(lines)
done_index = {}
for i, line in enumerate(lines):
    if '| apply |' not in line:
        continue
    m = re.search(r'\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*apply\s*\|', line)
    if not m:
        continue
    target, version = m.group(1).strip(), m.group(2).strip()
    expected = targets.get(target)
    if not expected or expected != version:
        continue
    out[i] = line.replace('| apply |', '| done |', 1)
    done_index[target] = i

# 同一 target 在 done 之前的旧 apply 行已经没有意义，标成 superseded，避免 pending 噪声。
for i, line in enumerate(lines):
    if '| apply |' not in line:
        continue
    m = re.search(r'\|\s*([^|]+?)\s*\|\s*([^|]+?)\s*\|\s*apply\s*\|', line)
    if not m:
        continue
    target = m.group(1).strip()
    if target in done_index and i < done_index[target]:
        out[i] = line.replace('| apply |', '| superseded |', 1)

open(path, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
PY
}

CANDIDATE_FILES="$(mktemp)"
for f in "$WATCH_DIR"/reports/apply-*.json; do
  [[ -f "$f" ]] || continue
  [[ "$(jq -r '.status // ""' "$f" 2>/dev/null)" == "ok" ]] || continue
  b="$(jq -r '.branch // ""' "$f" 2>/dev/null)"
  if [[ -n "$b" ]] && valid_branch "$b"; then
    echo "$b" >> "$CANDIDATE_FILES"
  else
    log "WARN: $f 的 branch 非法或为空，已忽略"
  fi
done
mapfile -t CANDIDATES < <(sort -u "$CANDIDATE_FILES")
rm -f "$CANDIDATE_FILES"

if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
  log "没有待合并的 status=ok 分支"
  exit 0
fi

# Module gate: a disabled profile module must not run even when invoked manually.
if [[ "$(uw_cfg 'if .modules.merge.enabled == null then true else .modules.merge.enabled end')" != "true" ]]; then
  log "profile 中 modules.merge.enabled=false，退出"
  exit 0
fi

log "=== 合并阶段 ${TODAY}：候选 ${#CANDIDATES[@]} 个分支（dry-run=${DRY_RUN}） ==="

if [[ $DRY_RUN -eq 1 ]]; then
  for b in "${CANDIDATES[@]}"; do printf '  $ merge %s -> $BASE\n' "$b"; done
  exit 0
fi

cd "$ROOT"

# 先同步远端分支引用（GitHub 偶发 503，重试 3 次）
fetch_origin() {
  local i
  for i in 1 2 3; do
    if git -C "$ROOT" fetch "$REMOTE" --prune >>"$LOG" 2>&1; then
      return 0
    fi
    log "git fetch 失败（第 ${i} 次），10 秒后重试"
    sleep 10
  done
  return 1
}
fetch_origin || { log "ERROR: git fetch 连续失败，本轮放弃"; exit 1; }

if ! git worktree list --porcelain | grep -x "worktree $MERGE_WT" >/dev/null; then
  git worktree add --detach "$MERGE_WT" "$BASE_REF" >>"$LOG" 2>&1 \
    || { log "ERROR: 创建 merge worktree 失败"; exit 1; }
else
  git -C "$MERGE_WT" fetch "$REMOTE" "$BASE" >>"$LOG" 2>&1 || { log "ERROR: merge worktree fetch 失败"; exit 1; }
  git -C "$MERGE_WT" reset --hard "$BASE_REF" >>"$LOG" 2>&1
fi

# 逐个合并；冲突跳过该分支，继续合并其余
MERGED=()
ALREADY_MERGED=()
CONFLICTED=()
HELD=()
for b in "${CANDIDATES[@]}"; do
  if ! git rev-parse --verify --quiet "refs/remotes/$REMOTE/$b" >/dev/null; then
    log "跳过 ${b}：远端分支不存在（可能已被合并或删除）"
    continue
  fi

  # 优先读本轮独立记录 apply-<batch>-<stamp>.json；旧批次回退到 apply-<batch>.json。
  # 没有记录、记录与分支不匹配、或 targets 不可信时拒绝合并（fail closed）。
  f="$(record_for_branch "$b")"
  if [[ ! -f "$f" ]]; then
    log "跳过 ${b}：缺少 apply 记录（拒绝无记录合并）"
    continue
  fi
  if [[ "$(jq -r '.branch // ""' "$f" 2>/dev/null)" != "$b" ]]; then
    log "跳过 ${b}：$(basename "$f") 的 branch 不匹配"
    continue
  fi
  if ! jq -e --slurpfile t "$WATCH_DIR/targets.json" \
    '(.targets | type == "array" and length > 0) and all(.targets[]; $t[0][.] != null)' \
    "$f" >/dev/null 2>&1; then
    log "跳过 ${b}：$(basename "$f") 的 targets 无效"
    continue
  fi
  record_commit="$(jq -r '.commit // ""' "$f" 2>/dev/null)"
  if [[ -n "$record_commit" ]] && ! git -C "$ROOT" merge-base --is-ancestor "$record_commit" "$REMOTE/$b" 2>/dev/null; then
    log "跳过 ${b}：记录的 commit 不在分支上"
    continue
  fi

  # 分支已完全合入 main 时跳过，避免产生空 merge 提交；但记录仍要回写
  # decisions，否则 pending 会永远显示“陈旧：已实施，未回写 done”。
  if git merge-base --is-ancestor "$REMOTE/$b" "$BASE_REF"; then
    log "跳过 ${b}：已合入 $BASE"
    if [[ -f "$f" ]]; then
      jq --arg ts "$STAMP" '.status="merged" | .mergedAt=$ts' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    fi
    ALREADY_MERGED+=("$b")
    continue
  fi
  # 人工裁决优先：ignore/manual/superseded/done 的分支不合并；
  # UI 风险 target 还需要同版本的 visual-ok。
  skip_decision=""
  held_visual=""
  while IFS= read -r vt; do
    [[ -n "$vt" ]] || continue
    vv="$(jq -r --arg t "$vt" '(.versions // {})[$t] // (.version // "")' "$f" 2>/dev/null)"
    act="$(decision_action "$vt" "$vv")"
    case "$act" in
      ignore|manual|superseded|done|watch) skip_decision="${vt}(${act})" ;;
      visual-ok) ;;
      *)
        if is_visual_target "$vt" && ! visual_ok "$vt" "$vv"; then
          held_visual="$held_visual ${vt}(${vv})"
        fi
        ;;
    esac
  done < <(jq -r '.targets[]?' "$f")
  if [[ -n "$skip_decision" ]]; then
    log "跳过 ${b}：裁决为 ${skip_decision}"
    continue
  fi
  if [[ -n "$held_visual" ]]; then
    HELD+=("$b:$held_visual")
    log "跳过 ${b}：等待视觉确认${held_visual}（decide.sh <target> <version> visual-ok \"已检查\"）"
    continue
  fi

  if git -C "$MERGE_WT" merge --no-ff --no-edit "$REMOTE/$b" >>"$LOG" 2>&1; then
    MERGED+=("$b")
    log "合并 $b ✅"
  else
    # 冲突：放弃这个分支，继续合并其余分支（下一轮由实施阶段重建合并分支）
    git -C "$MERGE_WT" merge --abort >>"$LOG" 2>&1 || true
    CONFLICTED+=("$b")
    log "WARN: 合并 $b 冲突，跳过（不阻断其它分支）"
    if jq --arg ts "$STAMP" '.status="conflict" | .conflictAt=$ts' "$f" > "$f.tmp" 2>/dev/null; then
      chmod 600 "$f.tmp"
      mv "$f.tmp" "$f" 2>/dev/null || { log "WARN: 无法写入冲突标记 $f"; rm -f "$f.tmp"; }
    else
      log "WARN: 无法生成冲突标记 ${f}（jq 失败），记录仍为原状态"
      rm -f "$f.tmp"
    fi
  fi
done

if [[ ${#MERGED[@]} -eq 0 ]]; then
  log "没有成功合并的分支"
  if [[ ${#ALREADY_MERGED[@]} -gt 0 ]]; then
    mark_decisions_done "${ALREADY_MERGED[@]}"
    log "已回写 ${#ALREADY_MERGED[@]} 个已合入分支的 decisions"
  fi
  if [[ ${#CONFLICTED[@]} -gt 0 ]]; then
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并不完整 ${TODAY}" \
      --body "全部冲突：${CONFLICTED[*]}" --sound request || true
  fi
  if [[ ${#HELD[@]} -gt 0 ]]; then
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并等待视觉确认 ${TODAY}" \
      --body "未合并：${HELD[*]}" --sound request || true
  fi
  exit 0
fi
if [[ ${#HELD[@]} -gt 0 ]]; then
  log "有 ${#HELD[@]} 个分支等待视觉确认：${HELD[*]}"
fi
if [[ ${#CONFLICTED[@]} -gt 0 ]]; then
  log "有 ${#CONFLICTED[@]} 个分支冲突被跳过：${CONFLICTED[*]}"
fi

# 危险路径检查
FILES="$(git -C "$MERGE_WT" diff --name-only "$BASE_REF"...HEAD)"
# `set -e` would kill the script on rc=1 (the "clean" answer), so capture it
# explicitly and only then branch.
PROTECTED_RC=0
PROTECTED_HITS="$(printf '%s\n' "$FILES" | python3 "$UW_TOOL_ROOT/bin/check-protected-paths.py" "$UW_PROFILE_JSON")" || PROTECTED_RC=$?
case "$PROTECTED_RC" in
  0)
    log "ERROR: 改动包含受保护路径，拒绝合并"
    printf '%s\n' "$PROTECTED_HITS" | tee -a "$LOG"
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并被拒绝 ${TODAY}" --body "改动包含受保护路径" --sound request || true
    exit 1
    ;;
  1) : ;;
  *)
    log "ERROR: 受保护路径检查失败（rc=${PROTECTED_RC}），fail closed"
    printf '%s\n' "$PROTECTED_HITS" | tee -a "$LOG"
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并被阻断 ${TODAY}" --body "受保护路径检查失败，未推送" --sound request || true
    exit 1
    ;;
esac

# 在 merge worktree 里跑完整验证。代码执行统一走 sandbox-run；
# sandbox 不可用则整轮失败，绝不回退到宿主机直接跑 npm/go。
log "开始验证合并结果"
SANDBOX_RUN="$UW_GENERATED/sandbox/sandbox-run.sh"
sandbox_fail() {
  log "ERROR: $*"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并被沙箱阻断 ${TODAY}" \
    --body "$*" --sound request || true
  exit 1
}
[[ -x /usr/bin/sandbox-exec ]] || sandbox_fail 'sandbox-exec 不可用'
for _p in local net; do
  [[ -r "$UW_GENERATED/sandbox/upstream-watch-$_p.sb" ]] || sandbox_fail "缺少 sandbox profile: $_p"
done
[[ -x "$SANDBOX_RUN" ]] || sandbox_fail 'sandbox-run.sh 不可执行'
"$SANDBOX_RUN" merge local /usr/bin/true >/dev/null 2>&1 || sandbox_fail 'sandbox-run merge preflight 失败'

git -C "$MERGE_WT" clean -ffdx >>"$LOG" 2>&1 || sandbox_fail 'merge worktree clean 失败'
BEFORE_DIFF="$(git -C "$MERGE_WT" diff --binary 2>/dev/null)"

FAILED=0
# Verification steps come from the active profile's verify.merge[] array.
# Each entry: {name, profile, cmd[], env?}. @WT@ / {worktree} expand to the worktree.
run_verify_steps() {
  local stage="$1" wt="$2" count i name profile
  count="$(uw_cfg '.verify.merge | length')"
  for ((i = 0; i < count; i++)); do
    name="$(uw_cfg ".verify.merge[$i].name")"
    profile="$(uw_cfg ".verify.merge[$i].profile")"
    local -a cmd=()
    mapfile -t cmd < <(uw_cfg ".verify.merge[$i].cmd[]" | sed "s|@WT@|$wt|g; s|{worktree}|$wt|g")
    local -a envs=() prefix=()
    mapfile -t envs < <(uw_cfg ".verify.merge[$i].env // {} | to_entries[] | .key + \"=\" + .value" 2>/dev/null)
    (( ${#envs[@]} > 0 )) && prefix=(env "${envs[@]}")
    if ( cd "$wt" && "$SANDBOX_RUN" "$stage" "$profile" "${prefix[@]}" "${cmd[@]}" ) >>"$LOG" 2>&1; then
      log "  ✅ $name"
    else
      log "  ❌ $name"
      FAILED=1
    fi
  done
}
run_verify_steps merge "$MERGE_WT"
AFTER_DIFF="$(git -C "$MERGE_WT" diff --binary 2>/dev/null)"
if [[ "$AFTER_DIFF" != "$BEFORE_DIFF" ]]; then
  log "ERROR: 验证过程修改了 merge worktree 的跟踪文件，拒绝推送"
  FAILED=1
fi

# 依赖升级最容易在 Docker 阶段才暴露：本地用官方 registry，镜像用 npmmirror，
# 小众包在镜像站可能缺失。这里用 profile 的 verify.docker 配置预演一次。
DOCKER_ENABLED="$(uw_cfg 'if .verify.docker.enabled == null then false else .verify.docker.enabled end')"
if [[ "$DOCKER_ENABLED" == "true" ]]; then
  DOCKER_FILE="$(uw_cfg '.verify.docker.file // "Dockerfile"')"
  DOCKER_TARGET="$(uw_cfg '.verify.docker.target // ""')"
  DOCKER_TAG="$(uw_cfg '.verify.docker.tagPrefix // "upstream-watch-preflight"')-$$"
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    log "  · Docker 预演（$DOCKER_FILE${DOCKER_TARGET:+ --target $DOCKER_TARGET}）"
    docker_args=(-f "$DOCKER_FILE")
    [[ -n "$DOCKER_TARGET" ]] && docker_args+=(--target "$DOCKER_TARGET")
    if docker build "${docker_args[@]}" -t "$DOCKER_TAG" "$MERGE_WT" >>"$LOG" 2>&1; then
      log "  ✅ docker"
      docker rmi "$DOCKER_TAG" >/dev/null 2>&1 || true
    else
      log "  ❌ docker"
      FAILED=1
    fi
  else
    DOCKER_REQUIRED="$(uw_cfg 'if .verify.docker.required == null then false else .verify.docker.required end')"
    if [[ "$DOCKER_REQUIRED" == "true" ]]; then
      log "  ❌ docker：verify.docker.required=true 但 docker 不可用"
      FAILED=1
    else
      log "  · 跳过 docker：不可用且未标记 required（未验证，不阻断）"
      DOCKER_SKIPPED=1
    fi
  fi
else
  log "  · 跳过 docker：profile 未启用 verify.docker"
fi

if [[ $FAILED -ne 0 ]]; then
  log "ERROR: 合并后验证失败，不推送 $BASE"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并未推送 ${TODAY}" --body "验证失败，$BASE 未变动" --sound request || true
  exit 1
fi

if [[ $NO_PUSH -eq 1 ]]; then
  log "no-push：合并与验证完成，未推送 ${BASE}（彩排模式）；结果在 $MERGE_WT"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并彩排完成 ${TODAY}" --body "验证通过，未推送 $BASE" --sound none || true
  exit 0
fi

# 推送 $BASE
if ! git -C "$MERGE_WT" push "$REMOTE" "HEAD:$BASE" >>"$LOG" 2>&1; then
  log "ERROR: 推送 $BASE 失败（可能远端已前进），本轮不重试"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并推送失败 ${TODAY}" --body "$BASE 未变动，请下轮重试" --sound request || true
  exit 1
fi

NEW_SHA="$(git -C "$MERGE_WT" rev-parse --short HEAD)"
log "已推送 $BASE @ $NEW_SHA"

# 主工作区保持最新，否则下一轮巡检会读旧 go.mod/package-lock，产生假更新。
git -C "$ROOT" fetch "$REMOTE" "$BASE" >>"$LOG" 2>&1 || log "WARN: fetch origin main 失败"
if [[ "$(uw_cfg 'if .git.syncLocalMain == null then true else .git.syncLocalMain end')" == "true" ]]; then
  bash "$UW_TOOL_ROOT/bin/sync-local-main.sh" >>"$LOG" 2>&1 || log "WARN: 本地 $BASE 同步失败"
else
  log "syncLocalMain=false，跳过本地 $BASE 快进"
fi

# 标记 JSON 与 decisions，防止下一轮重复合并。每轮记录独立，不覆盖历史。
for b in "${MERGED[@]}"; do
  f="$(record_for_branch "$b")"
  [[ -f "$f" ]] && jq --arg ts "$STAMP" '.status="merged" | .mergedAt=$ts' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
done

# 只把「target + 版本都匹配」的 apply 行改成 done；已合入的分支也要补账。
mark_decisions_done "${MERGED[@]}" "${ALREADY_MERGED[@]}"

# state.json 可能被并发的巡检/触发流程改写；写入失败不阻断本轮的
# 已推送事实，只记录一次日志，避免 daily 把 merge 当失败再重试。
MERGE_STATUS="pushed"
SKIPPED_PARTS=()
(( ${#CONFLICTED[@]} > 0 )) && SKIPPED_PARTS+=("冲突 ${#CONFLICTED[@]}")
(( ${#HELD[@]} > 0 )) && SKIPPED_PARTS+=("待视觉确认 ${#HELD[@]}")
(( ${#SKIPPED_PARTS[@]} > 0 )) && MERGE_STATUS="pushed_with_skips"
MERGE_SKIPPED="$(IFS=';'; echo "${SKIPPED_PARTS[*]:-}")"

if jq --arg ts "$STAMP" --arg b "${MERGED[*]}" --arg sha "$NEW_SHA" \
  --arg status "$MERGE_STATUS" --arg skipped "$MERGE_SKIPPED" \
  --argjson dockerSkipped "${DOCKER_SKIPPED:-0}" \
  '.lastMergeRun = {at: $ts, status: $status, branches: $b, mainSha: $sha, skipped: $skipped, dockerSkipped: ($dockerSkipped==1)}' \
  "$STATE" > "$STATE.tmp" 2>>"$LOG" && mv "$STATE.tmp" "$STATE" 2>>"$LOG"; then
  :
else
  log "WARN: state.json 写入失败（并发写入），$BASE 已推送 $NEW_SHA"
  rm -f "$STATE.tmp"
fi

MERGE_BODY="${#MERGED[@]} 个分支已合并并推送：${MERGED[*]}"
if [[ ${#HELD[@]} -gt 0 ]]; then
  MERGE_BODY="${MERGE_BODY}；等待视觉确认：${HELD[*]}"
fi
if [[ "$MERGE_STATUS" == "pushed_with_skips" ]]; then
  MERGE_BODY="${MERGE_BODY}；未合并：${MERGE_SKIPPED}"
fi
bash "$UW_TOOL_ROOT/bin/notify.sh" "上游已合并到 $BASE ${TODAY}" \
  --body "$MERGE_BODY" --sound request || true

log "=== done ==="
