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

ARGS=(check --json)
(( FORCE )) && ARGS+=(--force)
[[ -n "$SLUG" ]] && ARGS+=(--slug "$SLUG")

PY_RC=0
OUT="$(python3 "$TOOL_ROOT/bin/web-watch.py" "${ARGS[@]}" 2>>"$LOG")" || PY_RC=$?
printf '%s\n' "$OUT" >> "$LOG"

if ! printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then
  log "ERROR: 网页巡检未返回有效 JSON（python rc=${PY_RC}）"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "$(uw_cfg '.notifications.titlePrefix // "upstream-watch"') 网页巡检异常" \
    --body "检查器崩溃或无输出（rc=${PY_RC}），见日志" --sound request || true
  exit 1
fi

CHANGED="$(printf '%s' "$OUT" | jq -r '.changed | length')"
ERRORS="$(printf '%s' "$OUT" | jq -r '.errors | length')"
CHECKED="$(printf '%s' "$OUT" | jq -r '.checked | length')"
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
  exit 1
fi
exit 0
