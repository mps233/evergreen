#!/opt/homebrew/bin/bash
# Fast-forward the checked-out main worktree to origin/main after a watch/merge.
# Never resets or stashes: if local uncommitted changes overlap the incoming
# commit, git refuses and we leave the checkout untouched.
set -u

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile


LOG="$UW_LOGS/local-sync.log"
mkdir -p "$UW_LOGS"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG"; }

branch="$(git -C "$UW_PROJECT_ROOT" branch --show-current 2>/dev/null || true)"
if [[ "$branch" != "main" ]]; then
  log "跳过：主工作区当前分支是 ${branch:-unknown}，不是 main"
  exit 0
fi

if git -C "$UW_PROJECT_ROOT" merge --ff-only origin/main >>"$LOG" 2>&1; then
  log "本地 main 已同步到 $(git -C "$UW_PROJECT_ROOT" rev-parse --short main)"
else
  log "WARN: 本地 main 无法快进（可能有未提交改动与上游重叠）；未做 reset/stash"
fi
exit 0
