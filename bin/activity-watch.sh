#!/opt/homebrew/bin/bash
# Activity watch: optional read-only upstream module.
# Never changes code or triggers device/account side effects.
set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"

STATE="$WATCH_DIR/activity-state.json"
LOG_DIR="$WATCH_DIR/logs"
TODAY="$(date +%Y-%m-%d)"
STAMP="$(date +%Y-%m-%dT%H:%M:%S%z)"
LOG="$LOG_DIR/activity-$TODAY.log"
REPORT="$WATCH_DIR/reports/activity-$TODAY.md"

export HERDR_ENV=0
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

mkdir -p "$LOG_DIR" "$WATCH_DIR/reports"

if [[ "$(jq -r '.enabled // true' "$STATE")" != "true" ]]; then
  log "activity-state.json 里 enabled=false，退出"
  exit 0
fi

# README 的单一停止开关也覆盖这条独立线。
MAIN_STATE="$WATCH_DIR/state.json"
if [[ -f "$MAIN_STATE" && "$(jq -r '.enabled // true' "$MAIN_STATE")" != "true" ]]; then
  log "主开关 state.json enabled=false，退出"
  exit 0
fi


# Module gate: a disabled profile module must not run even when invoked manually.
if [[ "$(uw_cfg 'if .modules.activity.enabled == null then true else .modules.activity.enabled end')" != "true" ]]; then
  log "profile 中 modules.activity.enabled=false，退出"
  exit 0
fi

log "=== activity watch ${TODAY}（dry-run=${DRY_RUN}） ==="

MAX_TURNS="$(uw_cfg '.budgets.activity.maxTurns // 80')"
MAX_BUDGET="$(uw_cfg '.budgets.activity.maxBudgetUsd // 2')"
WORKSPACE_LABEL="$(uw_cfg .herdr.workspace)"
TAB_LABEL="$(uw_cfg .herdr.tabs.activity)"
AGENT="$(uw_cfg .herdr.agentPrefix)-activity"
SETTINGS="$UW_GENERATED/settings/activity-settings.json"

WS_ID="$(herdr workspace list | jq -r --arg label "$WORKSPACE_LABEL" \
  '.result.workspaces[] | select(.label==$label) | .workspace_id' | head -1)"
[[ -n "$WS_ID" ]] || { log "ERROR: 找不到 workspace $WORKSPACE_LABEL"; exit 1; }

TAB_ID="$(herdr tab list --workspace "$WS_ID" | jq -r --arg label "$TAB_LABEL" \
  '.result.tabs[] | select(.label==$label) | .tab_id' | head -1)"
if [[ -z "$TAB_ID" ]]; then
  if [[ $DRY_RUN -eq 1 ]]; then
    log "DRY: 会创建 tab $TAB_LABEL"
    TAB_ID="DRY"
  else
    TAB_JSON="$(herdr tab create --workspace "$WS_ID" --cwd "$ROOT" --label "$TAB_LABEL" --no-focus)"
    TAB_ID="$(printf '%s' "$TAB_JSON" | jq -r '.result.tab.tab_id')"
  fi
fi
log "tab=$TAB_ID"

if [[ $DRY_RUN -eq 1 ]]; then
  printf '  · 使用 agent %s，报告写到 %s\n' "$AGENT" "$REPORT"
  exit 0
fi

PANE="$(herdr pane list --workspace "$WS_ID" | jq -r --arg tab "$TAB_ID" \
  '.result.panes[] | select(.tab_id==$tab) | .pane_id' | head -1)"
[[ -n "$PANE" ]] || { log "ERROR: tab $TAB_ID 没有 pane"; exit 1; }

AGENT_STATUS="$(herdr agent get "$AGENT" 2>/dev/null | jq -r '.result.agent.agent_status // empty' || true)"
if [[ "$AGENT_STATUS" == "working" ]]; then
  log "上一轮活动监测还在跑，跳过本轮"
  exit 0
fi
if [[ "$AGENT_STATUS" == "blocked" ]]; then
  log "活动监测 agent 卡在权限对话框，跳过本轮"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "活动监测需要处理" --body "打开 $TAB_LABEL" --sound request || true
  exit 0
fi

if [[ -z "$AGENT_STATUS" ]]; then
  if ! herdr agent start "$AGENT" --kind claude --pane "$PANE" --timeout 300000 -- \
    --permission-mode dontAsk \
    --settings "$SETTINGS" \
    --max-turns "$MAX_TURNS" --max-budget-usd "$MAX_BUDGET" >>"$LOG" 2>&1; then
    log "ERROR: 启动 $AGENT 失败"
    exit 1
  fi
  sleep 3
fi

APPEND_PROMPT="$(uw_cfg '.modules.activity.appendPrompt // ""')"
if [[ -n "$APPEND_PROMPT" && "$APPEND_PROMPT" != /* ]]; then APPEND_PROMPT="$UW_PROFILE_HOME/$APPEND_PROMPT"; fi
PROMPT="请读取并执行 $UW_TOOL_ROOT/prompts/activity.md。本轮参数：
- 日期：${TODAY}
- 报告：${REPORT}
- facts：$UW_GENERATED/facts.md
${APPEND_PROMPT:+- 项目补充指令：$APPEND_PROMPT}
- 状态：${STATE}
- 先读完整 prompts/activity.md，再执行；只读，只写活动报告/状态；不运行设备/账号副作用、不改代码。
"
RUN_STATUS=ok
if ! herdr agent prompt "$AGENT" "$PROMPT" --wait --timeout 1800000 >>"$LOG" 2>&1; then
  log "活动监测 agent 结束但状态非 done"
  RUN_STATUS=partial
fi

if [[ ! -f "$REPORT" ]]; then
  REPORT="$(ls -t "$WATCH_DIR"/reports/activity-*.md 2>/dev/null | head -1 || true)"
fi

NEED=0
if [[ -n "${REPORT:-}" && -f "$REPORT" ]]; then
  NEED=$(grep -c '| activity-review |' "$REPORT" || true)
  log "报告：${REPORT}（需要适配 ${NEED:-0} 条）"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "$(uw_cfg '.notifications.activityTitle // (.displayName + " 活动监测")') ${TODAY}" \
    --body "需要适配 ${NEED:-0} 条；报告已生成" --sound request || true
else
  log "未生成活动报告"
  RUN_STATUS=failed
  bash "$UW_TOOL_ROOT/bin/notify.sh" "活动监测未生成报告" --body "查看 $TAB_LABEL" --sound request || true
fi

jq --arg ts "$STAMP" --arg report "${REPORT:-}" --arg status "$RUN_STATUS" \
  '.lastRun = {at: $ts, status: $status, report: $report}' \
  "$STATE" > "$STATE.tmp"
if ! jq -e . "$STATE.tmp" >/dev/null 2>&1; then
  log "ERROR: state.json 序列化失败，保留原文件"; rm -f "$STATE.tmp"
elif ! mv "$STATE.tmp" "$STATE"; then
  log "ERROR: state.json 替换失败"; rm -f "$STATE.tmp"
fi
if [[ "$RUN_STATUS" != "ok" ]]; then
  log "活动监测结束：status=$RUN_STATUS"
fi

log "=== done ==="
