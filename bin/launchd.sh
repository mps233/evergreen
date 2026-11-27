#!/opt/homebrew/bin/bash
# Install / remove the rendered launchd jobs for the active profile.
# Usage: uw launchd install|uninstall|print

set -euo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile

PLIST_DIR="$UW_GENERATED/launchd"
AGENTS_DIR="$HOME/Library/LaunchAgents"

list_plists() {
  ls "$PLIST_DIR"/*.plist 2>/dev/null || true
}

cmd="${1:-print}"
case "$cmd" in
  print)
    if ! list_plists | grep -q .; then
      echo "没有已渲染的 plist；先运行: uw render"
      exit 2
    fi
    for f in $(list_plists); do
      label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null || basename "$f" .plist)"
      printf '%s\n' "$label"
    done
    ;;
  install)
    if ! list_plists | grep -q .; then
      echo "没有已渲染的 plist；先运行: uw render" >&2
      exit 2
    fi
    mkdir -p "$AGENTS_DIR"
    for f in $(list_plists); do
      label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null)"
      [[ "$label" == "$(uw_cfg .launchd.labelPrefix)".* ]] || {
        echo "拒绝安装外来 label: $label" >&2; exit 1; }
      cp "$f" "$AGENTS_DIR/$label.plist"
      chmod 600 "$AGENTS_DIR/$label.plist"
      launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
      launchctl enable "gui/$(id -u)/$label" 2>/dev/null || true
      launchctl bootstrap "gui/$(id -u)" "$AGENTS_DIR/$label.plist"
      echo "installed $label"
    done
    ;;
  uninstall)
    for f in $(list_plists); do
      label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null)"
      [[ -n "$label" ]] || continue
      launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
      rm -f "$AGENTS_DIR/$label.plist"
      echo "removed $label"
    done
    ;;
  *)
    echo "用法: uw launchd install|uninstall|print" >&2
    exit 2
    ;;
esac
