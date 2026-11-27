#!/opt/homebrew/bin/bash
# Fast-forward the checked-out base branch to the profile base ref after a watch/merge.
# Never resets or stashes: if local uncommitted changes overlap the incoming
# commit, git refuses and we leave the checkout untouched.
set -u

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile


LOG="$UW_LOGS/local-sync.log"
mkdir -p "$UW_LOGS"

log() { printf
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"
 '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >>"$LOG"; }

branch="$(git -C "$UW_PROJECT_ROOT" branch --show-current 2>/dev/null || true)"
if [[ "$branch" != "$BASE" ]]; then
  log "跳过：主工作区当前分支是 ${branch:-unknown}，不是 $BASE"
  exit 0
fi

if git -C "$UW_PROJECT_ROOT" merge --ff-only "$BASE_REF" >>"$LOG" 2>&1; then
  log "本地 $BASE 已同步到 $(git -C "$UW_PROJECT_ROOT" rev-parse --short "$BASE_REF")"
else
  log "WARN: 本地 $BASE 无法快进（可能有未提交改动与上游重叠）；未做 reset/stash"
fi
exit 0
