#!/opt/homebrew/bin/bash
# decisions.md 变更触发器：用户（或巡检 agent）写入 apply 行后，
# debounce 到文件稳定，再加锁执行 apply.sh；apply 自己完成验证、合并和推送。
# launchd 由 bin/com.mps233.lapluma.upstream-apply.plist 的 WatchPaths 调用。
set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"

DECISIONS="$WATCH_DIR/decisions.md"
STATE="$WATCH_DIR/state.json"
LOG_DIR="$WATCH_DIR/logs"
TODAY="$(date +%Y-%m-%d)"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"

LOG="$LOG_DIR/apply-trigger-$TODAY.log"

export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

mkdir -p "$LOG_DIR"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

[[ "$(jq -r '.enabled' "$STATE")" == "true" ]] || { log "已停用，退出"; exit 0; }
[[ "$(jq -r '.autoApply // false' "$STATE")" == "true" ]] || { log "autoApply=false，退出（只巡检不改代码）"; exit 0; }
[[ -f "$DECISIONS" ]] || { log "decisions.md 不存在，退出"; exit 0; }

# WatchPaths 可能在原子写入过程中触发；等 mtime 连续两次不变再继续。
last=""
for _ in {1..15}; do
  cur="$(stat -f %m "$DECISIONS" 2>/dev/null || echo 0)"
  if [[ "$cur" == "$last" ]]; then
    break
  fi
  last="$cur"
  sleep 2
done

# The watch agent records chat confirmations in reports/decisions-reply-*.md.
# Consume them before deciding whether there is anything to apply.
bash "$UW_TOOL_ROOT/bin/consume-replies.sh" >>"$LOG" 2>&1 \
  || log "WARN: 会话转记失败（继续）"

# 没有 apply 行就退出；merge.sh 把 apply 改成 done 后也会触发这里。
if ! grep -q '| apply |' "$DECISIONS" 2>/dev/null; then
  log "没有 apply 条目，退出"
  exit 0
fi

LOCK="$WATCH_DIR/.apply-trigger.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  LOCK_MTIME="$(stat -f %m "$LOCK" 2>/dev/null || echo 0)"
  LOCK_AGE=$(( $(date +%s) - LOCK_MTIME ))
  if (( LOCK_AGE > 10800 )); then
    log "WARN: 清除超过 3 小时的 apply 锁"
    rmdir "$LOCK" 2>/dev/null || true
  fi
  mkdir "$LOCK" 2>/dev/null || { log "已有 apply 触发器在运行，退出"; exit 0; }
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

log "=== 检测到 apply 裁决，开始实施 ==="
DECISIONS_HASH="$(shasum -a 256 "$DECISIONS" | awk '{print $1}')"
for pass in 1 2 3; do
  if ! grep -q '| apply |' "$DECISIONS" 2>/dev/null; then
    break
  fi
  log "=== 实施第 ${pass} 轮 ==="
  # apply.sh merges its own verified batch; --no-merge here keeps that single
  # path authoritative and avoids a second merge round in the same trigger.
  if bash "$UW_TOOL_ROOT/bin/apply.sh" >>"$LOG" 2>&1; then
    log "apply 阶段完成（由 apply.sh 自行合并）"
  else
    log "apply 阶段失败，不执行 merge；请查看 apply 日志"
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游实施失败 ${TODAY}" \
      --body "apply 阶段失败，decisions.md 仍保留 apply 行" --sound request || true
    break
  fi
  # 用户在批次执行期间可能又追加了裁决；刷新基线后检查下一轮。
  git -C "$ROOT" fetch "$REMOTE" "$BASE" >>"$LOG" 2>&1 || log "WARN: fetch origin main 失败"
  python3 "$UW_TOOL_ROOT/bin/sync-installed.py" >>"$LOG" 2>&1 || log "installed 同步失败"

  # 只有用户在批次执行期间又追加了新的裁决，才进入下一轮。同一行 apply
  # 在 apply/merge 失败后保持 hash 不变，不能原地重复派发。
  NEXT_HASH="$(shasum -a 256 "$DECISIONS" | awk '{print $1}')"
  if [[ "$NEXT_HASH" == "$DECISIONS_HASH" ]]; then
    break
  fi
  DECISIONS_HASH="$NEXT_HASH"
done

log "=== done ==="
