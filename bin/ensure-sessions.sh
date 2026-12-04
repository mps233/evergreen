#!/opt/homebrew/bin/bash
# Make sure each enabled module's Claude session exists.
#
# The sessions live in the Rex server and are kept alive across rounds, but
# a machine sleep or a server restart can end the Claude processes and the
# block ends. Alma then shows no session at all until the next round. This
# runs from launchd on an interval and brings them back, so the four rows are
# there whenever the operator looks.
#
# Quiet by default; --verbose prints what it created.

set -uo pipefail
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"
uw_load_profile
# shellcheck source=lib/agent.sh
source "$DIR/lib/agent.sh"

VERBOSE=0
[[ "${1:-}" == "--verbose" ]] && VERBOSE=1
LOG_DIR="$UW_LOGS"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/sessions-$TODAY.log"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

module_enabled() {
  [[ "$(uw_cfg "if .modules.$1.enabled == null then true else .modules.$1.enabled end")" == "true" ]]
}

rc=0
ensure() {
  local label="$1" settings="$2"
  shift 2
  local after
  if after="$(uw_session_ensure "$label" "$UW_PROJECT_ROOT" --permission-mode dontAsk --settings "$settings" "$@" 2>>"$LOG")"; then
    (( VERBOSE )) && log "会话就绪 $label ($after)"
    return 0
  fi
  log "WARN: 无法创建会话 $label"
  rc=1
}

uw_agent_available || { log "Rex 不可用"; exit 1; }

if module_enabled watch; then
  UW_SESSION_TITLE="$(uw_cfg '.herdr.tabTitles.watch // .herdr.tabs.watch')"
  ensure "$(uw_cfg .herdr.tabs.watch)" "$UW_GENERATED/settings/claude-settings.json" \
    --max-turns "$(uw_cfg '.budgets.watch.maxTurns // .herdr.watchMaxTurns // 45')" \
    --max-budget-usd "$(uw_cfg '.budgets.watch.maxBudgetUsd // .herdr.watchMaxBudgetUsd // 1.5')"
fi
if module_enabled activity; then
  UW_SESSION_TITLE="$(uw_cfg '.herdr.tabTitles.activity // .herdr.tabs.activity')"
  ensure "$(uw_cfg .herdr.tabs.activity)" "$UW_GENERATED/settings/activity-settings.json" \
    --max-turns "$(uw_cfg '.budgets.activity.maxTurns // 80')" \
    --max-budget-usd "$(uw_cfg '.budgets.activity.maxBudgetUsd // 2')"
fi
if module_enabled research; then
  UW_SESSION_TITLE="$(uw_cfg '.herdr.tabTitles.research // .herdr.tabs.research')"
  ensure "$(uw_cfg .herdr.tabs.research)" "$UW_GENERATED/settings/research-settings.json" \
    --max-turns "$(uw_cfg '.budgets.research.maxTurns // 60')" \
    --max-budget-usd "$(uw_cfg '.budgets.research.maxBudgetUsd // 2')"
fi
if module_enabled apply; then
  export CLAUDE_CODE_SHELL_PREFIX="$UW_GENERATED/sandbox/sandbox-prefix.sh" UPSTREAM_WATCH_PROJECT="$UW_SLUG" HERDR_ENV=0
  UW_SESSION_TITLE="$(uw_cfg '.herdr.tabTitles.apply // .herdr.tabs.apply')"
  ensure "$(uw_cfg .herdr.tabs.apply)" "$UW_GENERATED/settings/apply-settings.json" \
    --strict-mcp-config --mcp-config "$UW_GENERATED/settings/apply-mcp.json" \
    --max-turns "$(uw_cfg '.budgets.apply.maxTurns // .herdr.applyMaxTurns // 150')" \
    --max-budget-usd "$(uw_cfg '.budgets.apply.maxBudgetUsd // .herdr.applyMaxBudgetUsd // 6')"
fi

exit "$rc"
