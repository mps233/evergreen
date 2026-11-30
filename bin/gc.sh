#!/opt/homebrew/bin/bash
# Garbage-collect merged apply worktrees, local merged branches, old logs and
# the reusable merge-worktree caches. Default is dry-run; --apply performs it.
#
# Usage:
#   bash bin/gc.sh                 # dry-run, default 1 day / 14 log days
#   bash bin/gc.sh --apply         # apply
#   bash bin/gc.sh --days 0 --apply
#   bash bin/gc.sh --log-days 7 --apply
#
# Only worktrees whose HEAD is already an ancestor of the profile base ref are removed.
# Unmerged worktrees are always kept. Remote branches are never deleted.

set -uo pipefail

export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"
NPM_WORKDIR="$(uw_cfg '.packageManagers.npm.workdir // "client"')"

LOG="$WATCH_DIR/logs/gc-$TODAY.log"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"

mkdir -p "$WATCH_DIR/logs"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

# merge.sh uses runtime/locks/.merge.lock; older runs left it at runtime/.merge.lock.
MERGE_LOCK="$UW_LOCKS/.merge.lock"
LEGACY_MERGE_LOCK="$WATCH_DIR/.merge.lock"
APPLY_LOCK="$WATCH_DIR/.apply-trigger.lock"

pipeline_lock() {
  local p
  for p in "$APPLY_LOCK" "$MERGE_LOCK" "$LEGACY_MERGE_LOCK"; do
    [[ -d "$p" ]] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}

DAYS="$(uw_cfg '.modules.gc.days // 1' 2>/dev/null || echo 1)"
LOG_DAYS=14
APPLY=0
if [[ "$(uw_cfg 'if .modules.gc.enabled == null then true else .modules.gc.enabled end')" != "true" ]]; then
  log "profile 中 modules.gc.enabled=false，退出"
  exit 0
fi
while [[ $# -gt 0 ]]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --days) DAYS="${2:-1}"; shift 2 || shift ;;
    --log-days) LOG_DAYS="${2:-14}"; shift 2 || shift ;;
    --help|-h)
      sed -n '2,14p' "$0"
      exit 0
      ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

if active_lock="$(pipeline_lock)"; then
  log "流水线锁 $(basename "$active_lock") 存在，跳过本轮 GC"
  exit 0
fi

if ! mkdir "$WATCH_DIR/.gc.lock" 2>/dev/null; then
  log "已有 GC 在运行，退出"
  exit 0
fi
trap 'rmdir "$WATCH_DIR/.gc.lock" 2>/dev/null || true' EXIT

BEFORE_MB="$(du -sm "$WATCH_DIR/worktrees" 2>/dev/null | awk '{print $1}')"
[[ "$BEFORE_MB" =~ ^[0-9]+$ ]] || BEFORE_MB=0
REMOVED=0
KEPT=0
WILL_FREE_MB=0

log "=== GC 开始（dry-run=$((1 - APPLY))，worktree 保留 ${DAYS} 天，日志保留 ${LOG_DAYS} 天） ==="
git -C "$ROOT" worktree prune >>"$LOG" 2>&1 || true

while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  case "$path" in
    "$WATCH_DIR"/worktrees/*) ;;
    *) continue ;;
  esac
  if pipeline_lock >/dev/null; then
    log "流水线锁出现，停止本轮 GC"
    break
  fi
  AGE="$(file_age_seconds "$path")"
  [[ "$AGE" =~ ^[0-9]+$ ]] || AGE=0
  if (( AGE < DAYS * 86400 )); then
    log "保留 $(basename "$path")（$(human_age "$AGE")，未到保留期）"
    KEPT=$((KEPT + 1))
    continue
  fi
  if ! git -C "$path" merge-base --is-ancestor HEAD "$BASE_REF" 2>/dev/null; then
    log "保留 $(basename "$path")（HEAD 不在 ${BASE_REF}，可能未合并）"
    KEPT=$((KEPT + 1))
    continue
  fi
  BRANCH="$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if (( APPLY )); then
    if git -C "$ROOT" worktree remove --force "$path" >>"$LOG" 2>&1; then
      log "移除 worktree $(basename "$path")"
      if [[ "$BRANCH" == "$BRANCH_PREFIX"* ]]; then
        git -C "$ROOT" branch -d "$BRANCH" >>"$LOG" 2>&1 || true
      fi
      REMOVED=$((REMOVED + 1))
    else
      log "WARN: 移除 $(basename "$path") 失败"
    fi
  else
    log "将移除 worktree $(basename "$path")${BRANCH:+（${BRANCH}）}"
    P_MB="$(du -sm "$path" 2>/dev/null | awk '{print $1}')"
    [[ "$P_MB" =~ ^[0-9]+$ ]] || P_MB=0
    WILL_FREE_MB=$((WILL_FREE_MB + P_MB))
    REMOVED=$((REMOVED + 1))
  fi
done < <(git -C "$ROOT" worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2}')

# 已合并但没有 worktree 的本地分支也清理（远程分支不动）。
if (( APPLY )); then
  while IFS= read -r branch; do
    [[ -n "$branch" ]] || continue
    git -C "$ROOT" branch -d "$branch" >>"$LOG" 2>&1 || true
  done < <(git -C "$ROOT" branch --merged "$BASE_REF" --format='%(refname:short)' "$BRANCH_PREFIX*" 2>/dev/null)
fi

# merge-worktree 的依赖缓存可以随时重建；无 merge 锁时删除。
MERGE_CACHE_MB="$(du -sm "$WATCH_DIR/merge-worktree/$NPM_WORKDIR/node_modules" "$WATCH_DIR/merge-worktree/.npm-cache" 2>/dev/null | awk '{s+=$1} END{print s+0}')"
if [[ -d "$MERGE_LOCK" ]] || [[ -d "$LEGACY_MERGE_LOCK" ]]; then
  log "merge 正在运行，跳过 merge-worktree 缓存清理"
elif (( APPLY )); then
  rm -rf "$WATCH_DIR/merge-worktree/$NPM_WORKDIR/node_modules" "$WATCH_DIR/merge-worktree/.npm-cache"
  log "清理 merge-worktree 依赖缓存（${MERGE_CACHE_MB}MB）"
else
  log "将清理 merge-worktree 依赖缓存（${MERGE_CACHE_MB}MB）"
fi

# 旧日志与 partials。
OLD_LOGS="$(find "$WATCH_DIR/logs" -maxdepth 1 -type f -name '*.log' -mtime +"$LOG_DAYS" 2>/dev/null)"
if [[ -n "$OLD_LOGS" ]]; then
  if (( APPLY )); then
    printf '%s\n' "$OLD_LOGS" | while IFS= read -r f; do rm -f "$f"; done
    log "删除 $LOG_DAYS 天前的日志"
  else
    log "将删除 $LOG_DAYS 天前的日志：$(printf '%s\n' "$OLD_LOGS" | wc -l | tr -d ' ') 个"
  fi
fi
OLD_PARTIALS="$(find "$WATCH_DIR/partials" -maxdepth 1 -type f -mtime +"$DAYS" 2>/dev/null)"
if [[ -n "$OLD_PARTIALS" ]] && (( APPLY )); then
  printf '%s\n' "$OLD_PARTIALS" | while IFS= read -r f; do rm -f "$f"; done
  log "清理旧 partials"
fi

AFTER_MB="$(du -sm "$WATCH_DIR/worktrees" 2>/dev/null | awk '{print $1}')"
[[ "$AFTER_MB" =~ ^[0-9]+$ ]] || AFTER_MB=0
if (( APPLY )); then
  FREED=$((BEFORE_MB - AFTER_MB + MERGE_CACHE_MB))
else
  FREED=$((WILL_FREE_MB + MERGE_CACHE_MB))
fi
(( FREED < 0 )) && FREED=0
log "=== GC 完成：worktrees ${BEFORE_MB}MB → ${AFTER_MB}MB，移除 ${REMOVED} 个，保留 ${KEPT} 个；约释放 ${FREED}MB ==="

if (( APPLY )) && (( FREED > 1024 )); then
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游 GC 释放空间 ${TODAY}" \
    --body "worktrees ${BEFORE_MB}MB → ${AFTER_MB}MB，约 ${FREED}MB" --sound none || true
fi
