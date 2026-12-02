#!/opt/homebrew/bin/bash
# 上游巡检 · 实施阶段（并行）：对 decisions.md 里标记 apply 的 target
# 按 profile 的 ecosystem category 合成批次，每批一个 worktree + agent；
# agent 在 worktree 内改代码、验证、提交，并推送到 $BRANCH_PREFIX<category>-<stamp>。
set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"

STATE="$WATCH_DIR/state.json"
LOG_DIR="$WATCH_DIR/logs"
TODAY="$(date +%Y-%m-%d)"
STAMP="$(date +%Y-%m-%dT%H:%M:%S%z)"
LOG="$LOG_DIR/apply-$TODAY.log"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"
DECISIONS="${UPSTREAM_DECISIONS_FILE:-$WATCH_DIR/decisions.md}"
SANDBOX_PREFIX="$UW_GENERATED/sandbox/sandbox-prefix.sh"
SETTINGS="$UW_GENERATED/settings/apply-settings.json"

export HERDR_ENV=0
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

DRY_RUN=0
NO_MERGE=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-merge) NO_MERGE=1 ;;
    *) echo "未知参数：$arg" >&2; exit 2 ;;
  esac
done
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }
run() { if [[ $DRY_RUN -eq 1 ]]; then printf '  $ %s\n' "$*"; else "$@"; fi; }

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


# Module gate: a disabled profile module must not run even when invoked manually.
if [[ "$(uw_cfg 'if .modules.apply.enabled == null then true else .modules.apply.enabled end')" != "true" ]]; then
  log "profile 中 modules.apply.enabled=false，退出"
  exit 0
fi


mkdir -p "$LOG_DIR" "$WATCH_DIR/worktrees" "$WATCH_DIR/reports"

require_state || exit 1
[[ "$(jq -r '.enabled' "$STATE")" == "true" ]] || { log "已停用，退出"; exit 0; }
if [[ "$(jq -r '.autoApply // false' "$STATE")" != "true" ]]; then
  [[ $DRY_RUN -eq 1 ]] && log "注意：autoApply=false，正式运行会跳过实施" || { log "autoApply=false，退出（只巡检不改代码）"; exit 0; }
fi

# 同一个 target + 版本已经有 status=ok/merged 的 apply 记录时，不再派发。
# daily 与 WatchPaths 可能在同一时刻触发；decisions 的 done 回写发生在 merge
# 之后，这里用 JSON 记录补上这段空窗，避免重复分支和重复前端构建。
already_applied() {
  local target="$1" version="$2" f
  for f in "$WATCH_DIR"/reports/apply-*.json; do
    [[ -f "$f" ]] || continue
    if jq -e --arg t "$target" --arg v "$version" '
      (.status == "ok" or .status == "merged") and
      ((.targets // [.target]) | index($t)) != null and
      ((.version // (.versions[$t] // "")) == $v)
    ' "$f" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

apply_line() {
  local target="$1"
  grep -F "| ${target} |" "$DECISIONS" 2>/dev/null | tail -1
}

apply_version() {
  apply_line "$1" | awk -F'|' '{gsub(/^ +| +$/,"",$3); print $3}'
}

# 生态与 deny 规则必须在收集 target 之前就绪。
TARGETS_FILE="$WATCH_DIR/targets.json"

target_ecosystem() {
  jq -r --arg t "$1" '.[$t].ecosystem // "unknown"' "$TARGETS_FILE" 2>/dev/null
}

# 永不自动实施：pinned / vendored / 数据源。与 classify.sh 的 DENY 保持一致。
mapfile -t DENY_TARGETS < <(jq -r '.policy.denyAutoApply[]?' "$UW_PROFILE_JSON" 2>/dev/null)

# 收集待实施 target：decisions.md 里 `| apply |` 的行，字段 2 是 target。
# agent 不再写 decisions.md；这里仍对每一行做 DENY / targets.json / 生态校验，
# 防止被注入的裁决行直接进入实施。
mapfile -t RAW_TARGETS < <(grep '| apply |' "$DECISIONS" 2>/dev/null \
  | awk -F'|' '{gsub(/^ +| +$/,"",$2); if ($2!="") print $2}' | sort -u)
TARGETS=()
for T in "${RAW_TARGETS[@]}"; do
  for D in "${DENY_TARGETS[@]}"; do
    if [[ "$T" == "$D" ]]; then
      log "跳过 ${T}：pinned/vendored target 不进入自动实施"
      continue 2
    fi
  done
  if ! jq -e --arg t "$T" 'has($t)' "$TARGETS_FILE" >/dev/null 2>&1; then
    log "跳过 ${T}：targets.json 未登记"
    continue
  fi
  if [[ "$(target_ecosystem "$T")" == "external" ]]; then
    log "跳过 ${T}：external target 需要人工安装通道（不走 apply）"
    continue
  fi
  # 只看该 target 的最后一条裁决：旧版本的 apply 行可能还留在文件里，
  # 不能因为它在就重新派发（例如 1.81.0 已 done，旧的 1.80.0 apply 不能触发降级）。
  LATEST="$(apply_line "$T")"
  if [[ -z "$LATEST" ]] || [[ "$LATEST" != *"| apply |"* ]]; then
    log "跳过 ${T}：最新裁决不是 apply（可能已 done/ignore/watch）"
    continue
  fi
  V="$(apply_version "$T")"
  if [[ -n "$V" ]] && already_applied "$T" "$V"; then
    log "跳过 ${T}@${V}：已有 status=ok/merged 的实施记录"
    continue
  fi
  TARGETS+=("$T")
done
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  log "没有需要实施的 apply 条目"
  exit 0
fi
# 按 profile 的 ecosystem category 分组：同一 lockfile / 同一生态的 target
# 合成一个批次，避免多个分支重写同一 lockfile。类别由 profile.ecosystems 决定，
# 不在这里硬编码包名——新增 target 只需在 profile 里登记。

# 固定三类 apply 会话：前端（npm/registry）、后端（Go）、运行时（external）。
# 每个类别只复用同一个 agent/pane，避免每次 target 都新建一个会话。
STAMP_SAFE="$(date +%Y%m%d-%H%M%S)"
APPLIED="$WATCH_DIR/reports/$TODAY-applied-$STAMP_SAFE.md"
declare -A CATEGORY_TARGETS
mapfile -t CATEGORY_ORDER < <(uw_cfg '[.ecosystems[]?.category] | map(select(. != null)) | unique | .[]' 2>/dev/null)
(( ${#CATEGORY_ORDER[@]} )) || CATEGORY_ORDER=(frontend backend runtime)
for T in "${TARGETS[@]}"; do
  eco="$(target_ecosystem "$T")"
  category="$(jq -r --arg e "$eco" '.ecosystems[$e].category // "runtime"' "$UW_PROFILE_JSON" 2>/dev/null)"
  [[ -n "$category" ]] || category=runtime
  if [[ -n "${CATEGORY_TARGETS[$category]:-}" ]]; then
    CATEGORY_TARGETS[$category]="${CATEGORY_TARGETS[$category]},$T"
  else
    CATEGORY_TARGETS[$category]="$T"
  fi
done

# 批次定义：category|targets
BATCHES=()
for category in "${CATEGORY_ORDER[@]}"; do
  [[ -n "${CATEGORY_TARGETS[$category]:-}" ]] && BATCHES+=("$category|${CATEGORY_TARGETS[$category]}")
done

# 把批次写成机器可读文件，agent 与 merge.sh 都读这一份。
# dry-run 只打印计划，不落盘。
BATCH_JSON="$WATCH_DIR/reports/batches-$STAMP_SAFE.json"
if [[ $DRY_RUN -eq 0 ]]; then
  {
    printf '['
    first=1
    for B in "${BATCHES[@]}"; do
      name="${B%%|*}"
      targets_csv="${B#*|}"
      [[ $first -eq 0 ]] && printf ','
      first=0
      printf '{"batch":"%s","branch":"%s%s-%s","targets":[%s]}' \
        "$name" "$BRANCH_PREFIX" "$name" "$STAMP_SAFE" \
        "$(printf '%s' "$targets_csv" | awk -F, '{for(i=1;i<=NF;i++){printf "%s\"%s\"", (i>1?",":""), $i}}')"
    done
    printf ']\n'
  } > "$BATCH_JSON"
fi

log "=== upstream apply ${TODAY}：${#TARGETS[@]} 个 target / ${#BATCHES[@]} 个批次（dry-run=${DRY_RUN}） ==="
for B in "${BATCHES[@]}"; do log "  批次 ${B%%|*} ← ${B#*|}"; done
log "批次清单：$BATCH_JSON"

if [[ $DRY_RUN -eq 1 ]]; then
  for B in "${BATCHES[@]}"; do
    printf '  · 批次 %s ← %s，分支 %s%s-%s\n' "${B%%|*}" "${B#*|}" "$BRANCH_PREFIX" "${B%%|*}" "$STAMP_SAFE"
  done
  exit 0
fi

sandbox_fail() {
  log "ERROR: $*"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游实施被沙箱阻断 ${TODAY}" \
    --body "$*" --sound request || true
  exit 1
}

[[ -x /usr/bin/sandbox-exec ]] || sandbox_fail 'sandbox-exec 不可用'
for _p in local net git-local git-net; do
  [[ -r "$UW_GENERATED/sandbox/upstream-watch-$_p.sb" ]] || sandbox_fail "缺少 sandbox profile: $_p"
done
[[ -x "$SANDBOX_PREFIX" ]] || sandbox_fail 'sandbox-prefix.sh 不可执行'
jq -e --arg p "$SANDBOX_PREFIX" '.env.CLAUDE_CODE_SHELL_PREFIX == $p' "$SETTINGS" >/dev/null 2>&1 \
  || sandbox_fail "apply-settings.json 缺少 CLAUDE_CODE_SHELL_PREFIX"
"$SANDBOX_PREFIX" /usr/bin/true >/dev/null 2>&1 || sandbox_fail 'sandbox-prefix preflight 失败'
mkdir -p "$WATCH_DIR/cache/go-build" "$WATCH_DIR/cache/go-mod" "$WATCH_DIR/cache/go-path" "$WATCH_DIR/cache/npm"
SLOTS_DIR="$WATCH_DIR/apply-slots"
mkdir -p "$SLOTS_DIR"
chmod 700 "$SLOTS_DIR" 2>/dev/null || true
# A slot from an earlier round points the guard at a worktree that GC may have
# removed. Drop slots whose worktree is gone so a stale pin cannot deny or
# misdirect this round.
for slot in "$SLOTS_DIR"/*.json; do
  [[ -f "$slot" ]] || continue
  slot_wt="$(jq -r '.worktree // empty' "$slot" 2>/dev/null)"
  if [[ -z "$slot_wt" || ! -d "$slot_wt" ]]; then
    log "清理失效 apply slot：$(basename "$slot")"
    rm -f "$slot"
  fi
done

# The agent creates the worktree itself; make sure the base ref it will pass to
# `git worktree add` exists and is as fresh as we can get it.
git -C "$ROOT" fetch "$REMOTE" "$BASE" >>"$LOG" 2>&1 || log "WARN: fetch $BASE_REF 失败，沿用现有引用"
git -C "$ROOT" rev-parse --verify --quiet "$BASE_REF^{commit}" >/dev/null \
  || { log "ERROR: 找不到基线 $BASE_REF"; exit 1; }

# The apply agent needs the watch report sections that justified these targets.
LATEST_REPORT="$(ls -t "$WATCH_DIR"/reports/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md 2>/dev/null | head -1 || true)"

WORKSPACE_LABEL="$(uw_cfg .herdr.workspace)"
APPLY_TAB="$(uw_cfg .herdr.tabs.apply)"
CONCURRENCY="$(uw_cfg '.modules.apply.maxParallel // empty' 2>/dev/null || true)"
[[ -n "$CONCURRENCY" ]] || CONCURRENCY="$(jq -r '.maxParallel // 4' "$STATE")"
MAX_TURNS="$(uw_cfg '.budgets.apply.maxTurns // .herdr.applyMaxTurns // 150')"
MAX_BUDGET="$(uw_cfg '.budgets.apply.maxBudgetUsd // .herdr.applyMaxBudgetUsd // 6')"

WS_ID="$(herdr workspace list | jq -r --arg label "$WORKSPACE_LABEL" \
  '.result.workspaces[] | select(.label==$label) | .workspace_id' | head -1)"
[[ -n "$WS_ID" ]] || { log "ERROR: 找不到 workspace"; exit 1; }

TAB_ID="$(herdr tab list --workspace "$WS_ID" | jq -r --arg label "$APPLY_TAB" \
  '.result.tabs[] | select(.label==$label) | .tab_id' | head -1)"

# No tab with that label: an agent from an earlier round may still be alive in
# one. Reuse its tab instead of opening another — every new tab leaves a closed
# session behind in the UI, and a run of them is just noise. A tab is only
# created when no apply agent exists at all.
if [[ -z "$TAB_ID" ]]; then
  for B in "${BATCHES[@]}"; do
    probe_agent="$(uw_cfg .herdr.applyAgentPrefix)-${B%%|*}"
    probe_tab="$(herdr agent get "$probe_agent" 2>/dev/null | jq -r '.result.agent.tab_id // empty' || true)"
    if [[ -n "$probe_tab" ]] && herdr tab list --workspace "$WS_ID" 2>/dev/null \
        | jq -e --arg t "$probe_tab" '.result.tabs[] | select(.tab_id==$t)' >/dev/null 2>&1; then
      TAB_ID="$probe_tab"
      log "复用已有 apply tab（${probe_agent}）：$TAB_ID"
      break
    fi
  done
fi

if [[ -z "$TAB_ID" ]]; then
  if [[ $DRY_RUN -eq 1 ]]; then
    log "DRY: 会创建 tab $APPLY_TAB"
    TAB_ID="DRY"
  else
    TAB_JSON="$(herdr tab create --workspace "$WS_ID" --cwd "$ROOT" --label "$APPLY_TAB" --env "CLAUDE_CODE_SHELL_PREFIX=$SANDBOX_PREFIX" --env "UPSTREAM_WATCH_PROJECT=$UW_SLUG" --env "HERDR_ENV=0" --no-focus)"
    TAB_ID="$(printf '%s' "$TAB_JSON" | jq -r '.result.tab.tab_id')"
  fi
fi
log "tab=$TAB_ID"

BASE_PANE="$(herdr pane list --workspace "$WS_ID" | jq -r --arg tab "$TAB_ID" \
  '.result.panes[] | select(.tab_id==$tab) | .pane_id' | head -1)"
[[ -n "$BASE_PANE" ]] || { log "ERROR: apply tab 里没有 pane"; exit 1; }
log "base pane=$BASE_PANE"

PIDS=()
for idx in "${!BATCHES[@]}"; do
  BATCH="${BATCHES[$idx]}"
  BATCH_NAME="${BATCH%%|*}"
  BATCH_TARGETS="${BATCH#*|}"
  SAFE="$BATCH_NAME"
  AGENT="$(uw_cfg .herdr.applyAgentPrefix)-$BATCH_NAME"
  WT="$WATCH_DIR/worktrees/$BATCH_NAME-$STAMP_SAFE"
  BRANCH="$BRANCH_PREFIX$BATCH_NAME-$STAMP_SAFE"
  SLOT_FILE="$SLOTS_DIR/$BATCH_NAME.json"

  (
    set -e
    case "$BATCH_NAME" in
      *[!A-Za-z0-9._-]*) log "ERROR: 批次名含非法字符：$BATCH_NAME"; exit 1 ;;
    esac
    if herdr agent get "$AGENT" >/dev/null 2>&1; then
      AGENT_STATUS="$(herdr agent get "$AGENT" 2>/dev/null | jq -r '.result.agent.agent_status // empty' || true)"
      if [[ "$AGENT_STATUS" == "working" || "$AGENT_STATUS" == "blocked" ]]; then
        log "WARN: ${AGENT} 状态 ${AGENT_STATUS}，跳过批次 ${BATCH_NAME}"
        exit 1
      fi
    fi

    jq -n --arg wt "$WT" --arg br "$BRANCH" --arg batch "$BATCH_NAME" --arg stamp "$STAMP_SAFE" \
      '{worktree: $wt, branch: $br, batch: $batch, stamp: $stamp}' > "$SLOT_FILE.tmp"
    chmod 600 "$SLOT_FILE.tmp"
    mv "$SLOT_FILE.tmp" "$SLOT_FILE"

    if ! herdr agent get "$AGENT" >/dev/null 2>&1; then
      STARTED=0
      for attempt in 1 2 3; do
        # 只启动带 CLAUDE_CODE_SHELL_PREFIX 的新 pane；不要复用旧的无 env pane。
        SPLIT_JSON="$(herdr pane split "$BASE_PANE" --direction down --cwd "$ROOT" \
          --env "CLAUDE_CODE_SHELL_PREFIX=$SANDBOX_PREFIX" --env "UW_APPLY_WORKTREE=$WT" \
          --env "UW_APPLY_SLOT=$BATCH_NAME" --env "UW_APPLY_BRANCH=$BRANCH" \
          --env "UPSTREAM_WATCH_PROJECT=$UW_SLUG" --env "HERDR_ENV=0" --no-focus 2>/dev/null || true)"
        NEW_PANE="$(printf '%s' "$SPLIT_JSON" | jq -r '.result.pane.pane_id // empty' 2>/dev/null || true)"
        if [[ -n "$NEW_PANE" ]]; then
          if herdr agent start "$AGENT" --kind claude --pane "$NEW_PANE" --timeout 300000 -- \
            --permission-mode dontAsk \
            --settings "$SETTINGS" \
            --strict-mcp-config --mcp-config "$UW_GENERATED/settings/apply-mcp.json" \
            --max-turns "$MAX_TURNS" --max-budget-usd "$MAX_BUDGET" >>"$LOG" 2>&1; then
            STARTED=1
            break
          fi
        fi
        sleep 5
      done
      if [[ $STARTED -eq 0 ]]; then
        log "ERROR: 无法启动 ${AGENT}，跳过该批次"
        exit 1
      fi
    fi

    # Wait for the TUI to become ready before submitting; a fresh pane can
    # otherwise reject the first prompt (herdr agent_prompt_stalled).
    if ! herdr agent wait "$AGENT" --until idle --timeout 90000 >/dev/null 2>&1; then
      log "WARN: $AGENT 未在 90s 内进入 idle，仍尝试提交 prompt"
    fi

    APPEND_PROMPT="$(uw_cfg '.modules.apply.appendPrompt // ""')"
PROMPT="请读取并执行 $UW_TOOL_ROOT/prompts/apply.md。本轮参数：
- 日期：$TODAY
- 批次：$BATCH_NAME
- target：$BATCH_TARGETS
- worktree：$WT
- 分支：$BRANCH
- 基线：$BASE_REF
- 报告：$WATCH_DIR/reports/$TODAY-applied-$SAFE-$STAMP_SAFE.md
- 记录：$WATCH_DIR/reports/apply-$SAFE-$STAMP_SAFE.json
- 巡检报告：${LATEST_REPORT:-无}
- 批次清单：$BATCH_JSON
- facts：$UW_GENERATED/facts.md
${APPEND_PROMPT:+- 项目补充指令：$APPEND_PROMPT}
- 裁决：$WATCH_DIR/decisions.md（只看这些 target 的 apply 行）
- 先读完整 prompts/apply.md，再执行；只在 worktree 改代码，不碰主工作区/${BASE}，不改 profile 的受保护路径。
"

    if herdr agent prompt "$AGENT" "$PROMPT" --wait --timeout 7200000 >>"$LOG" 2>&1; then
      log "批次 $BATCH_NAME 完成"
    else
      log "批次 $BATCH_NAME 结束但状态非 done"
    fi
  ) &
  PIDS+=($!)

  while [[ "$(jobs -rp | wc -l | tr -d ' ')" -ge "$CONCURRENCY" ]]; do
    wait -n || true
  done
done

[[ $DRY_RUN -eq 1 ]] && exit 0

for pid in "${PIDS[@]}"; do wait "$pid" || log "WARN: 实施任务失败 pid=$pid"; done

# 合并执行记录
{
  echo "# 升级执行记录 $TODAY"
  echo
  echo "**本轮**：${#TARGETS[@]} 个 target 并行实施。"
  for B in "${BATCHES[@]}"; do
    SAFE="$(printf '%s' "${B%%|*}" | tr '/:@.' '----')"
    f="$WATCH_DIR/reports/$TODAY-applied-$SAFE-$STAMP_SAFE.md"
    echo
    if [[ -f "$f" ]]; then cat "$f"; else echo "## ${B%%|*}"; echo; echo "_未产出记录。_"; fi
  done
} > "$APPLIED"

# 记录真实状态：任一批次没有 status=ok 的独立记录，就写 partial，而不是永远 ok。
APPLY_STATUS="ok"
for B in "${BATCHES[@]}"; do
  SAFE="$(printf '%s' "${B%%|*}" | tr '/:@.' '----')"
  REC="$WATCH_DIR/reports/apply-$SAFE-$STAMP_SAFE.json"
  [[ -f "$REC" ]] || REC="$WATCH_DIR/reports/apply-$SAFE.json"
  if [[ ! -f "$REC" ]] || [[ "$(jq -r '.status // ""' "$REC" 2>/dev/null)" != "ok" ]]; then
    APPLY_STATUS="partial"
    log "WARN: 批次 $SAFE 未产出 status=ok 的独立记录"
  fi
done

# 并发流程可能同时写 state.json；失败不应让调用方误判“实施失败”并重派。
if jq --arg ts "$STAMP" --arg tab "$TAB_ID" --arg report "$TODAY-applied-$STAMP_SAFE.md" --arg status "$APPLY_STATUS" \
  '.lastApplyRun = {startedAt: $ts, status: $status, tab: $tab, report: $report}' \
  "$STATE" > "$STATE.tmp" 2>>"$LOG" && mv "$STATE.tmp" "$STATE" 2>>"$LOG"; then
  :
else
  log "WARN: state.json 写入失败（并发写入）"
  rm -f "$STATE.tmp"
fi

BRANCHES="$(git -C "$ROOT" branch --list "$BRANCH_PREFIX*" --format='%(refname:short)' | tr '\n' ' ')"
if [[ "$APPLY_STATUS" == "ok" ]]; then
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游升级已完成 $TODAY" \
    --body "分支：${BRANCHES:-无}" --sound request || true
else
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游升级未完成（${APPLY_STATUS}）$TODAY" \
    --body "未产出 ok 记录的批次导致状态为 ${APPLY_STATUS}；分支：${BRANCHES:-无}" --sound request || true
fi

# Apply owns the whole job now: a verified batch is merged and pushed from here.
# merge.sh re-runs the full verification against the merged tree, so the checks
# above are not trusted blindly. --no-merge is for dry runs and debugging.
MERGE_STATUS="skipped"
if (( DRY_RUN == 0 && NO_MERGE == 0 )) && [[ "$APPLY_STATUS" == "ok" ]]; then
  if [[ "$(uw_cfg 'if .policy.autoMergeAfterApply == null then true else .policy.autoMergeAfterApply end')" == "true" ]]; then
    log "=== 实施完成，开始合并 ==="
    if bash "$UW_TOOL_ROOT/bin/merge.sh" >>"$LOG" 2>&1; then
      MERGE_STATUS="done"
      log "=== 合并完成 ==="
    else
      MERGE_STATUS="failed"
      log "ERROR: 合并失败，分支保留：$BRANCHES"
      bash "$UW_TOOL_ROOT/bin/notify.sh" "上游合并失败 $TODAY" \
        --body "分支已推送但未合入 ${BASE}，查看 merge 日志" --sound request || true
    fi
  else
    log "autoMergeAfterApply=false，跳过合并"
  fi
elif [[ "$APPLY_STATUS" != "ok" ]]; then
  log "实施状态 ${APPLY_STATUS}，不合并"
else
  log "dry-run 或 --no-merge，不合并"
fi

log "=== done (apply=$APPLY_STATUS merge=$MERGE_STATUS) ==="
