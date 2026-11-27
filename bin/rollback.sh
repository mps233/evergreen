#!/opt/homebrew/bin/bash
# Roll back a commit on main in a dedicated worktree, validate it, then optionally push.
#
# Usage:
#   bash bin/rollback.sh <sha> --dry-run     # verify the commit can be reverted, no worktree
#   bash bin/rollback.sh <sha>               # revert + full validation, do not push
#   bash bin/rollback.sh <sha> --push        # revert + validation + push main
#   bash bin/rollback.sh <sha> --clean       # remove the rollback worktree after a no-push run
#
# Merge commits are reverted with -m 1. Pushing main triggers the Docker latest workflow.

set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"

WT="$WATCH_DIR/rollback-worktree"
LOCK="$WATCH_DIR/.rollback.lock"
TODAY="$(date +%Y-%m-%d)"
LOG="$WATCH_DIR/logs/rollback-$TODAY.log"
SANDBOX_RUN="$UW_TOOL_ROOT/bin/sandbox-run.sh"

export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/Users/miaopasi/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

usage() {
  sed -n '2,14p' "$0" >&2
  exit 2
}

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

SHA="${1:-}"
[[ -n "$SHA" ]] || usage
shift || true

PUSH=0
CLEAN=0
DRY=0
for arg in "$@"; do
  case "$arg" in
    --push) PUSH=1 ;;
    --clean) CLEAN=1 ;;
    --dry-run) DRY=1 ;;
    --help|-h) usage ;;
    *) echo "未知参数：$arg" >&2; usage ;;
  esac
done

mkdir -p "$WATCH_DIR/logs"
git -C "$ROOT" fetch origin main >>"$LOG" 2>&1 || { log "ERROR: fetch origin main 失败"; exit 1; }
SHA="$(git -C "$ROOT" rev-parse --verify "$SHA^{commit}")" || { log "ERROR: 找不到提交 $SHA"; exit 2; }
SHORT="$(git -C "$ROOT" rev-parse --short "$SHA")"
if ! git -C "$ROOT" merge-base --is-ancestor "$SHA" origin/main; then
  log "ERROR: $SHORT 不在 origin/main 上"
  exit 2
fi

PARENTS="$(git -C "$ROOT" rev-list --parents -n 1 "$SHA" | wc -w | tr -d ' ')"
if (( PARENTS > 2 )); then
  REVERT_ARGS=(-m 1 --no-edit "$SHA")
  KIND="merge commit（-m 1）"
else
  REVERT_ARGS=(--no-edit "$SHA")
  KIND="普通 commit"
fi

log "回滚目标 ${SHORT}（${KIND}）"
if (( DRY )); then
  log "dry-run：将执行 git revert ${REVERT_ARGS[*]}，并在 worktree 里跑全量验证；未创建 worktree。"
  exit 0
fi

if ! mkdir "$LOCK" 2>/dev/null; then
  log "已有回滚任务在运行，退出"
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

if git worktree list --porcelain | grep -qx "worktree $WT"; then
  git -C "$WT" reset --hard origin/main >>"$LOG" 2>&1
else
  if [[ -e "$WT" ]]; then
    log "ERROR: $WT 存在但不是干净的 worktree；请先手动检查"
    exit 1
  fi
  git -C "$ROOT" worktree add --detach "$WT" origin/main >>"$LOG" 2>&1
fi

if ! git -C "$WT" revert "${REVERT_ARGS[@]}" >>"$LOG" 2>&1; then
  git -C "$WT" revert --abort >>"$LOG" 2>&1 || true
  log "ERROR: revert 冲突，未推送；worktree 保留在 $WT"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游回滚失败 ${TODAY}" \
    --body "revert $SHORT 冲突" --sound request || true
  exit 1
fi
NEW_SHA="$(git -C "$WT" rev-parse --short HEAD)"
log "已生成回滚提交 ${NEW_SHA}，开始验证"

FAILED=0
sandbox_fail() {
  log "ERROR: $*"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游回滚被沙箱阻断 ${TODAY}" \
    --body "$*" --sound request || true
  exit 1
}
[[ -x /usr/bin/sandbox-exec ]] || sandbox_fail 'sandbox-exec 不可用'
for _p in local net; do
  [[ -r "$UW_TOOL_ROOT/bin/upstream-watch-$_p.sb" ]] || sandbox_fail "缺少 sandbox profile: $_p"
done
[[ -x "$SANDBOX_RUN" ]] || sandbox_fail 'sandbox-run.sh 不可执行'
"$SANDBOX_RUN" rollback local /usr/bin/true >/dev/null 2>&1 || sandbox_fail 'sandbox-run rollback preflight 失败'

git -C "$WT" clean -ffdx >>"$LOG" 2>&1 || sandbox_fail 'rollback worktree clean 失败'
BEFORE_DIFF="$(git -C "$WT" diff --binary 2>/dev/null)"

run_check() {
  local profile="$1" name="$2"; shift 2
  if ( cd "$WT" && "$SANDBOX_RUN" rollback "$profile" "$@" ) >>"$LOG" 2>&1; then
    log "  ✅ $name"
  else
    log "  ❌ $name"
    FAILED=1
  fi
}

run_check net   "go mod download" go -C "$WT/go" mod download
run_check net   "npm ci" npm ci --prefix "$WT/client" --cache "$WT/.npm-cache" --ignore-scripts
run_check local "go build" go -C "$WT/go" build ./...
run_check local "go test" go -C "$WT/go" test ./...
run_check local "go vet" go -C "$WT/go" vet ./...
run_check local "lint" npm --prefix "$WT/client" run lint
run_check local "type-check" npm --prefix "$WT/client" run type-check
run_check local "test" env NODE_OPTIONS=--no-experimental-webstorage npm --prefix "$WT/client" run test
run_check local "build" npm --prefix "$WT/client" run build

AFTER_DIFF="$(git -C "$WT" diff --binary 2>/dev/null)"
if [[ "$AFTER_DIFF" != "$BEFORE_DIFF" ]]; then
  log "ERROR: 回滚验证过程修改了跟踪文件，拒绝推送"
  FAILED=1
fi

if (( FAILED )); then
  log "ERROR: 回滚验证失败，未推送；worktree 保留在 $WT"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游回滚未推送 ${TODAY}" \
    --body "回滚 $SHORT 验证失败，main 未变动" --sound request || true
  exit 1
fi

if (( PUSH )); then
  log "验证通过，推送 main（会触发 Docker latest 发布）"
  if ! git -C "$WT" push origin HEAD:main >>"$LOG" 2>&1; then
    log "ERROR: 推送 main 失败"
    bash "$UW_TOOL_ROOT/bin/notify.sh" "上游回滚推送失败 ${TODAY}" \
      --body "回滚 $SHORT 未推送，main 未变动" --sound request || true
    exit 1
  fi
  log "已推送回滚 $NEW_SHA 到 main"
  git -C "$ROOT" fetch origin main >>"$LOG" 2>&1 || true
  bash "$UW_TOOL_ROOT/bin/sync-local-main.sh" >>"$LOG" 2>&1 || true
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游已回滚 ${TODAY}" \
    --body "$SHORT → $NEW_SHA 已推送到 main" --sound request || true
  echo "已回滚 $SHORT → $NEW_SHA 并推送 main。"
  echo "如果不想再次升级该依赖：bash $WATCH_DIR/bin/decide.sh <target> <version> ignore"
else
  log "彩排通过：${SHORT} → ${NEW_SHA}（未推送）"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "上游回滚彩排通过 ${TODAY}" \
    --body "$SHORT → $NEW_SHA 验证通过，未推送" --sound none || true
  echo "验证通过，未推送。结果在 $WT"
  echo "确认后推送：bash $WATCH_DIR/bin/rollback.sh $SHORT --push"
fi

if (( CLEAN )); then
  git -C "$ROOT" worktree remove --force "$WT" >>"$LOG" 2>&1 || true
  log "已移除 rollback worktree"
fi
