#!/opt/homebrew/bin/bash
# One-screen health/status for the upstream-watch pipeline.
# Read-only. Exit 0 = OK, 1 = warnings, 2 = failures.

set -uo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"


WARNINGS=0
FAILURES=0

ok()   { printf 'OK     %s\n' "$1"; }
info() { printf 'INFO   %s\n' "$1"; }
warn() { printf 'WARN   %s\n' "$1"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf 'FAIL   %s\n' "$1"; FAILURES=$((FAILURES + 1)); }

printf '%s 上游维护状态  %s\n' "$(uw_cfg .displayName 2>/dev/null || echo upstream-watch)" "$(date '+%Y-%m-%d %H:%M:%S')"
printf '%s\n' '────────────────────────────────────────────────────────────'

if ! jq -e . "$STATE" >/dev/null 2>&1; then
  fail "state.json 无法解析：$STATE"
  printf '\n结果：FAIL\n'
  exit 2
fi

ENABLED="$(jq -r '.enabled // false' "$STATE")"
AUTOAPPLY="$(jq -r '.autoApply // false' "$STATE")"
AUTOMERGE="$(jq -r '.autoMergeToMain // false' "$STATE")"
printf '开关   enabled=%s  autoApply=%s  autoMergeToMain=%s\n' "$ENABLED" "$AUTOAPPLY" "$AUTOMERGE"

# --- last watch -------------------------------------------------------------
LAST_WATCH_TS="$(jq -r '.lastRun.startedAt // ""' "$STATE")"
LAST_WATCH_STATUS="$(jq -r '.lastRun.status // ""' "$STATE")"
WATCH_AGE="$(age_seconds "$LAST_WATCH_TS")"
[[ "$WATCH_AGE" =~ ^[0-9]+$ ]] || WATCH_AGE=0
LAST_GROUPS_OK="$(jq -r '.lastRun.groupsOk // ""' "$STATE")"
LAST_GROUPS_TOTAL="$(jq -r '.lastRun.groupsTotal // ""' "$STATE")"
GROUPS_INFO=""
if [[ -n "$LAST_GROUPS_OK" && -n "$LAST_GROUPS_TOTAL" ]]; then
  GROUPS_INFO=" groups=$LAST_GROUPS_OK/$LAST_GROUPS_TOTAL"
fi
if [[ -z "$LAST_WATCH_TS" ]]; then
  warn '没有巡检记录（lastRun.startedAt 为空）'
elif (( WATCH_AGE > 172800 )); then
  fail "巡检 $(ts_clock "$LAST_WATCH_TS") $(human_age "$WATCH_AGE") status=${LAST_WATCH_STATUS}${GROUPS_INFO}（超过 48 小时）"
elif [[ "$LAST_WATCH_STATUS" == "failed" ]]; then
  fail "巡检 $(ts_clock "$LAST_WATCH_TS") $(human_age "$WATCH_AGE") status=failed${GROUPS_INFO}"
elif (( WATCH_AGE > 93600 )); then
  warn "巡检 $(ts_clock "$LAST_WATCH_TS") $(human_age "$WATCH_AGE") status=${LAST_WATCH_STATUS}${GROUPS_INFO}（超过 26 小时）"
elif [[ "$LAST_WATCH_STATUS" == "partial" ]]; then
  warn "巡检 $(ts_clock "$LAST_WATCH_TS") $(human_age "$WATCH_AGE") status=partial${GROUPS_INFO}"
else
  ok "巡检 $(ts_clock "$LAST_WATCH_TS") $(human_age "$WATCH_AGE") status=$LAST_WATCH_STATUS${GROUPS_INFO}"
fi

TOTAL_GROUPS="$(jq -r 'keys | length' "$GROUPS_FILE" 2>/dev/null || echo 0)"
HAVE_GROUPS=0
MISSING_GROUPS=""
while IFS= read -r gid; do
  [[ -n "$gid" ]] || continue
  if [[ -f "$REPORTS/$TODAY-$gid.md" ]]; then
    HAVE_GROUPS=$((HAVE_GROUPS + 1))
  else
    MISSING_GROUPS="$MISSING_GROUPS $gid"
  fi
done < <(jq -r 'keys[]' "$GROUPS_FILE" 2>/dev/null)

if [[ -f "$REPORTS/$TODAY.md" ]]; then
  ok "今日主报告 $TODAY.md  $(file_size "$REPORTS/$TODAY.md")  $(human_age "$(file_age_seconds "$REPORTS/$TODAY.md")")"
else
  LAST_WATCH_DATE="${LAST_WATCH_TS%%T*}"
  if [[ "$LAST_WATCH_DATE" == "$TODAY" ]]; then
    warn '今日主报告缺失（lastRun 已是今天）'
  elif (( WATCH_AGE > 93600 )); then
    warn "今日主报告缺失，最近一次是 $LAST_WATCH_DATE"
  else
    info "今日巡检尚未产出（上次 ${LAST_WATCH_DATE}）"
  fi
fi
if (( HAVE_GROUPS < TOTAL_GROUPS )); then
  warn "今日分组报告 ${HAVE_GROUPS}/${TOTAL_GROUPS}，缺:${MISSING_GROUPS}"
else
  info "今日分组报告 ${HAVE_GROUPS}/${TOTAL_GROUPS}"
fi

# --- last apply -------------------------------------------------------------
LAST_APPLY_TS="$(jq -r '.lastApplyRun.startedAt // ""' "$STATE")"
LAST_APPLY_STATUS="$(jq -r '.lastApplyRun.status // ""' "$STATE")"
APPLY_AGE="$(age_seconds "$LAST_APPLY_TS")"
[[ "$APPLY_AGE" =~ ^[0-9]+$ ]] || APPLY_AGE=0
if [[ -z "$LAST_APPLY_TS" ]]; then
  info '尚无实施记录'
elif [[ "$LAST_APPLY_STATUS" == "failed" || "$LAST_APPLY_STATUS" == "partial" ]]; then
  warn "实施 $(ts_clock "$LAST_APPLY_TS") $(human_age "$APPLY_AGE") status=$LAST_APPLY_STATUS"
else
  info "实施 $(ts_clock "$LAST_APPLY_TS") $(human_age "$APPLY_AGE") status=$LAST_APPLY_STATUS"
fi
LATEST_RECORD="$(ls -t "$REPORTS"/apply-*.json 2>/dev/null | head -1)"
if [[ -n "$LATEST_RECORD" ]]; then
  REC_STATUS="$(jq -r '.status // ""' "$LATEST_RECORD" 2>/dev/null)"
  REC_BRANCH="$(jq -r '.branch // ""' "$LATEST_RECORD" 2>/dev/null)"
  REC_TIME="$(jq -r '.finishedAt // ""' "$LATEST_RECORD" 2>/dev/null)"
  if [[ "$REC_STATUS" == "failed" ]]; then
    warn "最新实施记录 failed：$(basename "$LATEST_RECORD")  $REC_BRANCH"
  else
    info "最新实施记录 $(basename "$LATEST_RECORD") status=${REC_STATUS:-?}  $REC_BRANCH  $(ts_clock "$REC_TIME")"
  fi
fi

# --- last merge -------------------------------------------------------------
LAST_MERGE_TS="$(jq -r '.lastMergeRun.at // ""' "$STATE")"
LAST_MERGE_STATUS="$(jq -r '.lastMergeRun.status // ""' "$STATE")"
LAST_MERGE_SHA="$(jq -r '.lastMergeRun.mainSha // ""' "$STATE")"
MERGE_AGE="$(age_seconds "$LAST_MERGE_TS")"
[[ "$MERGE_AGE" =~ ^[0-9]+$ ]] || MERGE_AGE=0
if [[ -z "$LAST_MERGE_TS" ]]; then
  info '尚无合并记录'
elif [[ "$LAST_MERGE_STATUS" == "pushed" ]]; then
  ok "合并 $(ts_clock "$LAST_MERGE_TS") $(human_age "$MERGE_AGE") pushed $LAST_MERGE_SHA"
else
  warn "合并 $(ts_clock "$LAST_MERGE_TS") $(human_age "$MERGE_AGE") status=$LAST_MERGE_STATUS"
fi

# --- local main vs origin ---------------------------------------------------
LOCAL_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo '?')"
REMOTE_SHA="$(git -C "$ROOT" rev-parse --short "$BASE_REF" 2>/dev/null || echo '?')"
COUNTS="$(git -C "$ROOT" rev-list --left-right --count HEAD..."$BASE_REF" 2>/dev/null || echo '0	0')"
AHEAD="$(printf '%s' "$COUNTS" | awk '{print $1}')"
BEHIND="$(printf '%s' "$COUNTS" | awk '{print $2}')"
[[ "$AHEAD" =~ ^[0-9]+$ ]] || AHEAD=0
[[ "$BEHIND" =~ ^[0-9]+$ ]] || BEHIND=0
if (( BEHIND > 0 )); then
  warn "本地 main 落后 $BASE_REF $BEHIND 个提交（$LOCAL_SHA → ${REMOTE_SHA}，可运行 bin/sync-local-main.sh）"
elif (( AHEAD > 0 )); then
  info "本地 main 有 $AHEAD 个未推送提交（$LOCAL_SHA vs ${REMOTE_SHA}）"
else
  ok "本地 main 与 $BASE_REF 一致（${LOCAL_SHA}）"
fi

# --- locks ------------------------------------------------------------------
LOCK_FOUND=0
LOCK_PATHS=(
  "$WATCH_DIR/.apply-trigger.lock"
  "$WATCH_DIR/.merge.lock"
  "$UW_LOCKS/.merge.lock"
  "$UW_LOCKS/.watch.lock"
  "$WATCH_DIR/.rollback.lock"
  "$WATCH_DIR/.gc.lock"
  "$UW_LOCKS/.web-watch.lock"
)
for lp in "${LOCK_PATHS[@]}"; do
  [[ -d "$lp" ]] || continue
  LOCK_FOUND=1
  lock="${lp#"$WATCH_DIR"/}"
  LOCK_AGE="$(file_age_seconds "$lp")"
  [[ "$LOCK_AGE" =~ ^[0-9]+$ ]] || LOCK_AGE=0
  if (( LOCK_AGE > 7200 )); then
    fail "锁 $lock 已存在 $(human_age "$LOCK_AGE")，可能是崩溃残留"
  else
    info "锁 $lock 存在 $(human_age "$LOCK_AGE")（运行中？）"
  fi
done
(( LOCK_FOUND == 0 )) && ok '无残留锁'

# --- disk -------------------------------------------------------------------
WT_MB="$(du -sm "$WATCH_DIR/worktrees" 2>/dev/null | awk '{print $1}')"
[[ "$WT_MB" =~ ^[0-9]+$ ]] || WT_MB=0
WT_COUNT="$(ls -d "$WATCH_DIR"/worktrees/*/ 2>/dev/null | wc -l | tr -d ' ')"
MERGE_SIZE="$(file_size "$WATCH_DIR/merge-worktree")"
LOGS_SIZE="$(file_size "$WATCH_DIR/logs")"
REPORTS_SIZE="$(file_size "$REPORTS")"
CACHE_SIZE="$(file_size "$WATCH_DIR/cache")"
printf '磁盘   worktrees %s (%s 个)  merge-worktree %s  logs %s  reports %s  cache %s\n' \
  "$(du -sh "$WATCH_DIR/worktrees" 2>/dev/null | awk '{print $1}')" "$WT_COUNT" "$MERGE_SIZE" "$LOGS_SIZE" "$REPORTS_SIZE" "$CACHE_SIZE"
if (( WT_MB > 5120 )); then
  warn "worktrees 已超过 5G（${WT_MB}MB），建议清理旧的 worktrees/branches"
fi
CACHE_MB="$(du -sm "$WATCH_DIR/cache" 2>/dev/null | awk '{print $1}')"
[[ "$CACHE_MB" =~ ^[0-9]+$ ]] || CACHE_MB=0
if (( CACHE_MB > 2048 )); then
  warn "沙箱 cache 已超过 2G（${CACHE_MB}MB），可手动清理 cache/"
fi

# --- agent runtime ----------------------------------------------------------
# shellcheck source=lib/agent.sh
source "$DIR/lib/agent.sh"
if ! uw_agent_available; then
  fail 'Rex 不可用：巡检/实施无法启动'
elif ! "$UW_REX" api call server.status >/dev/null 2>&1; then
  fail 'Rex 服务未响应：巡检/实施无法启动'
else
  REX_VER="$("$UW_REX" whoami --json 2>/dev/null | jq -r '.rex_version // empty')"
  ok "agent runtime：Rex ${REX_VER:-unknown}"
fi

# --- notification channel ---------------------------------------------------
if ! command -v herdr >/dev/null 2>&1; then
  info 'herdr CLI 不可用：通知走 osascript 兜底'
else
  if grep -q '"reason":"disabled"' "$WATCH_DIR"/logs/*.log 2>/dev/null; then
    if command -v osascript >/dev/null 2>&1; then
      info 'herdr 通知曾返回 disabled；bin/notify.sh 会走 macOS osascript 兜底'
    else
      warn 'herdr 通知被禁用，且没有 osascript 兜底'
    fi
  else
    ok '通知：未发现 herdr disabled 记录'
  fi
fi

# --- sandbox ----------------------------------------------------------------
SBX_DIR="$UW_RUNTIME_ROOT/generated/sandbox"
SBX_PREFIX="$SBX_DIR/sandbox-prefix.sh"
SBX_RUN="$SBX_DIR/sandbox-run.sh"
SANDBOX_OK=1
[[ -x /usr/bin/sandbox-exec ]] || SANDBOX_OK=0
[[ -x "$SBX_PREFIX" ]] || SANDBOX_OK=0
[[ -x "$SBX_RUN" ]] || SANDBOX_OK=0
for _p in local net git-local git-net; do
  [[ -r "$SBX_DIR/upstream-watch-$_p.sb" ]] || SANDBOX_OK=0
done
if (( SANDBOX_OK )); then
  if "$SBX_PREFIX" /usr/bin/true >/dev/null 2>&1; then
    ok '沙箱：sandbox-exec + 4 profiles + prefix 可用'
  else
    fail '沙箱 preflight 失败：apply/merge 会 fail closed'
  fi
else
  info '沙箱：generated artifacts 未渲染（Phase 3）'
fi

# --- schedule ---------------------------------------------------------------
printf '计划   '
ENABLED_JOBS="$(jq -r '.launchd.jobs | to_entries[] | select(.value.enabled) | .key' "$UW_PROFILE_JSON" 2>/dev/null | tr '\n' ' ')"
if [[ -z "$ENABLED_JOBS" ]]; then
  printf '全部 disabled（%s）\n' "$UW_SLUG"
  info 'launchd：profile 中所有 job 均未启用'
else
  printf '%s\n' "$ENABLED_JOBS"
  LABEL_PREFIX="$(uw_cfg .launchd.labelPrefix)"
  if launchctl list 2>/dev/null | grep "$LABEL_PREFIX" >/dev/null; then
    info "launchd：已加载（$LABEL_PREFIX.*）"
  else
    warn "launchd：没有找到 $LABEL_PREFIX.* 任务"
  fi
fi

# --- pending ----------------------------------------------------------------
printf '\n待办\n'
PENDING_OUT="$(bash "$UW_TOOL_ROOT/bin/pending.sh" 2>/dev/null)"
if [[ -n "$PENDING_OUT" ]]; then
  printf '%s\n' "$PENDING_OUT"
else
  warn 'pending.sh 没有输出'
fi

# --- result -----------------------------------------------------------------
printf '\n结果：'
if (( FAILURES > 0 )); then
  printf 'FAIL（%d 个失败，%d 个警告）\n' "$FAILURES" "$WARNINGS"
  exit 2
elif (( WARNINGS > 0 )); then
  printf 'WARN（%d 个警告）\n' "$WARNINGS"
  exit 1
else
  printf 'OK\n'
  exit 0
fi
