#!/opt/homebrew/bin/bash
# 每日流水线：巡检 → 自动分类 → 实施已有裁决 → 合并 baseBranch。
# launchd 每天 09:07 调用。
#
# 需要你决定的条目由巡检 agent 在 Upstream Watch tab 直接问你；
# 你回复后 agent 写入 decisions.md，launchd 的 WatchPaths 会触发
# apply-on-decision.sh 实施并合并。这里只处理每天开始时已经存在的 apply 行。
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
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"

LOG="$LOG_DIR/daily-$TODAY.log"
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

mkdir -p "$LOG_DIR"
echo "[$(date +%H:%M:%S)] daily start" | tee -a "$LOG"

FAILED_STEPS=()
step() {
  local name="$1"; shift
  local rc=0
  bash "$@" >>"$LOG" 2>&1 || rc=$?
  if (( rc != 0 )); then
    echo "[$(date +%H:%M:%S)] ${name} 失败（rc=${rc}），3 秒后重试" | tee -a "$LOG"
    sleep 3
    rc=0
    bash "$@" >>"$LOG" 2>&1 || rc=$?
    if (( rc != 0 )); then
      echo "[$(date +%H:%M:%S)] ${name} 重试仍失败（rc=${rc}），继续下一步" | tee -a "$LOG"
      FAILED_STEPS+=("$name(rc=$rc)")
    fi
  fi
}

step 巡检 "$UW_TOOL_ROOT/bin/watch.sh"

# Chat confirmations recorded by the watch agents become real decisions here.
step 转记 "$UW_TOOL_ROOT/bin/consume-replies.sh"

# 日常维护（报告里标 | apply | 的）直接进实施队列，不打扰用户。
# autoApply=false 时只巡检：不分类、不写 decisions、不触发实施。
if [[ "$(jq -r '.autoApply // false' "$STATE")" == "true" ]]; then
  REPORT="$WATCH_DIR/reports/$TODAY.md"
  RUN_STATUS="$(jq -r '.lastRun.status // empty' "$STATE" 2>/dev/null || true)"
  RUN_STARTED="$(jq -r '.lastRun.startedAt // empty' "$STATE" 2>/dev/null || true)"
  RUN_DATE="${RUN_STARTED%%T*}"
  if [[ ! -f "$REPORT" ]]; then
    echo "[$(date +%H:%M:%S)] 没有本轮报告，跳过分类" | tee -a "$LOG"
  elif [[ "$RUN_DATE" != "$TODAY" ]]; then
    echo "[$(date +%H:%M:%S)] 报告不是本轮（lastRun=${RUN_DATE:-missing}），跳过分类" | tee -a "$LOG"
  elif [[ "$RUN_STATUS" != "ok" && "$RUN_STATUS" != "partial" ]]; then
    echo "[$(date +%H:%M:%S)] 巡检 status=${RUN_STATUS:-missing}，跳过自动分类" | tee -a "$LOG"
  else
    # classify.sh is Bash-3 compatible; /bin/bash avoids the transient
    # /opt/homebrew/bin/bash "cannot execute binary" failure seen under launchd.
    if ! /bin/bash "$UW_TOOL_ROOT/bin/classify.sh" "$REPORT" >>"$LOG" 2>&1; then
      echo "[$(date +%H:%M:%S)] 自动分类 失败，3 秒后重试" | tee -a "$LOG"
      sleep 3
      if ! /bin/bash "$UW_TOOL_ROOT/bin/classify.sh" "$REPORT" >>"$LOG" 2>&1; then
        echo "[$(date +%H:%M:%S)] 自动分类 重试仍失败，继续下一步" | tee -a "$LOG"
      fi
    fi
  fi
else
  echo "[$(date +%H:%M:%S)] autoApply=false，跳过自动分类" | tee -a "$LOG"
fi

# 需要决策的条目由巡检 agent 在 Upstream Watch tab 直接问；用户回复后
# decisions.md 的修改会由 launchd WatchPaths 触发 apply-on-decision.sh。
# 这里先消费本轮开始前已经存在的 apply 行。
if [[ "$(jq -r '.autoApply // false' "$STATE")" == "true" ]]; then
  # 和 WatchPaths 走同一个触发器：锁、apply、merge 是一条流水线，避免
  # daily 与文件监听同时派发同一批 target。
  step 实施 "$UW_TOOL_ROOT/bin/apply-on-decision.sh"
else
  echo "[$(date +%H:%M:%S)] autoApply=false，跳过实施" | tee -a "$LOG"
fi

# apply.sh merges its own batch. This is the fallback for branches a previous
# round pushed but could not merge (for example a merge that failed mid-way).
step 合并补漏 "$UW_TOOL_ROOT/bin/merge.sh"

# 收尾时再同步一次：merge 可能刚推完，或在别的流程里推过。
git -C "$ROOT" fetch "$REMOTE" "$BASE" >>"$LOG" 2>&1 || true
bash "$UW_TOOL_ROOT/bin/sync-local-main.sh" >>"$LOG" 2>&1 || true
python3 "$UW_TOOL_ROOT/bin/sync-installed.py" >>"$LOG" 2>&1 || true

# 网页源监控（modules.web.enabled 控制；没有源时是空操作）。
step 网页 "$UW_TOOL_ROOT/bin/web-watch.sh"

# 空间回收与状态告警：两者都幂等/去重，失败不影响主流水线。
bash "$UW_TOOL_ROOT/bin/gc.sh" --apply --days 1 >>"$LOG" 2>&1 \
  || { echo "[$(date +%H:%M:%S)] gc 失败（继续）" | tee -a "$LOG"; FAILED_STEPS+=(gc); }

# Final status check runs after the summary so it sees this round's result.
DAILY_STATUS=ok
if (( ${#FAILED_STEPS[@]} > 0 )); then
  DAILY_STATUS=failed
fi
if ! jq --arg ts "$(date +%Y-%m-%dT%H:%M:%S%z)" --arg status "$DAILY_STATUS" \
   --arg failed "$(IFS=' '; echo "${FAILED_STEPS[*]:-}")" \
  '.lastDailyRun = {at: $ts, status: $status, failedSteps: $failed}' \
  "$STATE" > "$STATE.tmp"; then
  # set -e must not abort here: a corrupt state is exactly when we still want
  # to notify and exit with the failure summary.
  echo "[$(date +%H:%M:%S)] state.json 写入失败（原文件未改动）" | tee -a "$LOG"
  rm -f "$STATE.tmp"
elif ! jq -e . "$STATE.tmp" >/dev/null 2>&1; then
  echo "[$(date +%H:%M:%S)] state.json 序列化结果无效" | tee -a "$LOG"; rm -f "$STATE.tmp"
elif ! mv "$STATE.tmp" "$STATE"; then
  echo "[$(date +%H:%M:%S)] state.json 替换失败" | tee -a "$LOG"; rm -f "$STATE.tmp"
fi

if [[ "$DAILY_STATUS" != "ok" ]]; then
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游日常流水线未完成 ${TODAY}" \
    --body "失败步骤：${FAILED_STEPS[*]}" --sound request || true
  echo "[$(date +%H:%M:%S)] daily done with failures: ${FAILED_STEPS[*]}" | tee -a "$LOG"
  bash "$UW_TOOL_ROOT/bin/status-watch.sh" >>"$LOG" 2>&1 \
    || echo "[$(date +%H:%M:%S)] status-watch 失败" | tee -a "$LOG"
  exit 1
fi

bash "$UW_TOOL_ROOT/bin/status-watch.sh" >>"$LOG" 2>&1 \
  || echo "[$(date +%H:%M:%S)] status-watch 失败" | tee -a "$LOG"
echo "[$(date +%H:%M:%S)] daily done" | tee -a "$LOG"
