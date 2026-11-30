#!/opt/homebrew/bin/bash
# Notification helper: try herdr, then fall back to macOS notifications.
# Usage: notify.sh "Title" --body "Body" [--sound request] [--dry-run]
# Exit 0 if at least one channel accepted it, 1 otherwise.

set -u

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
if ! declare -F uw_cfg >/dev/null 2>&1; then
  # shellcheck source=bin/lib/context.sh
  source "$TOOL_ROOT/bin/lib/context.sh"
  uw_load_profile
fi
CHANNELS="$(uw_cfg '.notifications.channels // [] | join(" ")' 2>/dev/null || true)"
want_channel() { [[ -z "$CHANNELS" || " $CHANNELS " == *" $1 "* ]]; }

title="${1:-$(uw_cfg '.notifications.titlePrefix // "upstream-watch"' 2>/dev/null || echo upstream-watch)}"
shift || true
body=""
sound="request"
dry_run=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --body) body="${2:-}"; shift 2 || shift ;;
    --sound) sound="${2:-request}"; shift 2 || shift ;;
    --dry-run) dry_run=1; shift ;;
    *) shift ;;
  esac
done

escape_applescript() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

if (( dry_run )); then
  printf 'notify: title=%s body=%s\n' "$title" "$body"
  command -v herdr >/dev/null 2>&1 && printf '  herdr: yes\n' || printf '  herdr: no\n'
  command -v osascript >/dev/null 2>&1 && printf '  osascript: yes\n' || printf '  osascript: no\n'
  command -v terminal-notifier >/dev/null 2>&1 && printf '  terminal-notifier: yes\n' || printf '  terminal-notifier: no\n'
  exit 0
fi

if want_channel herdr && command -v herdr >/dev/null 2>&1; then
  out="$(herdr notification show "$title" --body "$body" --sound "$sound" 2>&1 || true)"
  if [[ "$out" == *'"shown":true'* ]]; then
    exit 0
  fi
  # Any non-"shown":true answer (including {"reason":"disabled"}) falls through
  # to the macOS channels instead of silently dropping the notification.
fi

if want_channel osascript && command -v osascript >/dev/null 2>&1; then
  if osascript -e "display notification \"$(escape_applescript "$body")\" with title \"$(escape_applescript "$title")\"" >/dev/null 2>&1; then
    exit 0
  fi
fi

if want_channel terminal-notifier && command -v terminal-notifier >/dev/null 2>&1; then
  if terminal-notifier -title "$title" -message "$body" >/dev/null 2>&1; then
    exit 0
  fi
fi

printf '[%s] NOTIFY %s: %s\n' "$(date +%H:%M:%S)" "$title" "$body" >&2
exit 1
