#!/opt/homebrew/bin/bash
# Check the profile's web sources and write change reports.
# Usage: web-watch.sh [--force] [--slug SLUG]
set -uo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/common.sh
source "$TOOL_ROOT/bin/lib/common.sh"

if [[ "$(uw_cfg 'if .modules.web.enabled == null then false else .modules.web.enabled end')" != "true" ]]; then
  echo "modules.web.enabled=false，跳过"
  exit 0
fi

FORCE=0
SLUG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --force) FORCE=1; shift ;;
    --slug) SLUG="${2:?}"; shift 2 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
done

LOG="$UW_LOGS/web-$TODAY.log"
mkdir -p "$UW_LOGS" "$UW_REPORTS"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

LOCK="$UW_LOCKS/.web-watch.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  log "网页巡检已在运行，跳过"
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

ARGS=(check --json)
(( FORCE )) && ARGS+=(--force)
[[ -n "$SLUG" ]] && ARGS+=(--slug "$SLUG")

if ! OUT="$(python3 "$TOOL_ROOT/bin/web-watch.py" "${ARGS[@]}" 2>>"$LOG")"; then
  log "网页巡检部分失败"
fi
printf '%s\n' "$OUT" >> "$LOG"

CHANGED="$(printf '%s' "$OUT" | jq -r '.changed | length' 2>/dev/null || echo 0)"
ERRORS="$(printf '%s' "$OUT" | jq -r '.errors | length' 2>/dev/null || echo 0)"
CHECKED="$(printf '%s' "$OUT" | jq -r '.checked | length' 2>/dev/null || echo 0)"
log "网页巡检：checked=$CHECKED changed=$CHANGED errors=$ERRORS"

if (( CHANGED > 0 )); then
  NAMES="$(printf '%s' "$OUT" | jq -r '.changed[].name' | paste -sd '、' -)"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "$(uw_cfg '.notifications.titlePrefix // "upstream-watch"') 网页变化" \
    --body "$NAMES" --sound request || true
fi
if (( ERRORS > 0 )); then
  BODY="$(printf '%s' "$OUT" | jq -r '.errors[] | .name + ": " + .error' | head -3 | paste -sd '；' -)"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "$(uw_cfg '.notifications.titlePrefix // "upstream-watch"') 网页巡检失败" \
    --body "$BODY" --sound request || true
fi
exit 0
