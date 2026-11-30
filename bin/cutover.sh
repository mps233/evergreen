#!/opt/homebrew/bin/bash
# Cut over (or roll back) the launchd jobs for the active profile.
# Default is a read-only check. --apply installs the new namespace and unloads
# the legacy jobs; --rollback reverses that. Old files are never deleted.

set -euo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/common.sh
source "$TOOL_ROOT/bin/lib/common.sh"

MODE=check
case "${1:-}" in
  --apply) MODE=apply ;;
  --rollback) MODE=rollback ;;
  --check|'') MODE=check ;;
  *) echo "用法: cutover.sh [--check|--apply|--rollback]" >&2; exit 2 ;;
esac

PLIST_DIR="$UW_GENERATED/launchd"
LEGACY_DIR="$(uw_cfg '.launchd.legacyPlistDir // ""')"
LEGACY_REMOVED="$(uw_cfg 'if .launchd.legacyRemoved == null then false else .launchd.legacyRemoved end')"
mapfile -t LEGACY_LABELS < <(uw_cfg '.launchd.legacyLabels // [] | .[]')
UID_NUM="$(id -u)"

new_labels() {
  local f
  for f in "$PLIST_DIR"/*.plist; do
    [[ -f "$f" ]] || continue
    /usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null || true
  done
}

legacy_plist() {
  local label="$1"
  printf '%s/%s.plist' "$LEGACY_DIR" "$label"
}

check() {
  local ok=1
  [[ -d "$PLIST_DIR" ]] || { echo "缺少新 plist 目录：${PLIST_DIR}（先运行 uw render）"; ok=0; }
  for f in "$PLIST_DIR"/*.plist; do
    [[ -f "$f" ]] || continue
    if plutil -lint "$f" >/dev/null 2>&1; then
      echo "OK    new  $(basename "$f" .plist)"
    else
      echo "FAIL  new  $(basename "$f" .plist) 无效"; ok=0
    fi
  done
  if [[ "$LEGACY_REMOVED" == "true" ]]; then
    echo "INFO  legacy scheduler already removed; automatic rollback unavailable"
  else
    for label in "${LEGACY_LABELS[@]}"; do
      local f; f="$(legacy_plist "$label")"
      if [[ -f "$f" ]]; then
        echo "OK    legacy ${label}（可回滚）"
      else
        echo "WARN  legacy $label 缺失：$f"; ok=0
      fi
    done
  fi
  (( ok )) || return 1
}

apply() {
  check >/dev/null || { echo "预检失败，未做任何变更"; check; exit 1; }
  "$TOOL_ROOT/bin/launchd.sh" install
  [[ "$LEGACY_REMOVED" == "true" ]] && { echo "legacy scheduler already removed; nothing to boot out"; return 0; }
  for label in "${LEGACY_LABELS[@]}"; do
    launchctl bootout "gui/$UID_NUM/$label" 2>/dev/null || true
    # bootout only affects this session; disable persists across login/reboot.
    launchctl disable "gui/$UID_NUM/$label" 2>/dev/null || true
    echo "booted out and disabled legacy $label"
  done
}

rollback() {
  if [[ "$LEGACY_REMOVED" == "true" ]]; then
    echo "ERROR: legacy scheduler was removed; automatic rollback is unavailable." >&2
    echo "Old code remains in git commit dd79e394; staged plists are in $UW_RUNTIME_ROOT/legacy/launchd." >&2
    exit 1
  fi
  for f in "$PLIST_DIR"/*.plist; do
    [[ -f "$f" ]] || continue
    local label; label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null)"
    [[ -n "$label" ]] || continue
    launchctl bootout "gui/$UID_NUM/$label" 2>/dev/null || true
    launchctl disable "gui/$UID_NUM/$label" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$label.plist"
    echo "booted out and removed new $label"
  done
  for label in "${LEGACY_LABELS[@]}"; do
    local f; f="$(legacy_plist "$label")"
    launchctl enable "gui/$UID_NUM/$label" 2>/dev/null || true
    [[ -f "$f" ]] || { echo "WARN 缺少 legacy plist：$f"; continue; }
    launchctl bootstrap "gui/$UID_NUM" "$f" 2>/dev/null \
      || echo "WARN 无法 bootstrap ${label}（可能仍加载）"
    echo "restored legacy $label"
  done
}

case "$MODE" in
  check) echo "== cutover check ($UW_SLUG) =="; check ;;
  apply) apply ;;
  rollback) rollback ;;
esac
