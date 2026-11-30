#!/opt/homebrew/bin/bash
# 技术研究探索：独立的本地工作流，主动发现可接入的新技术，只出提案。
# 不修改代码、不安装依赖、不触发实施/合并。
set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime
ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"

STATE="$WATCH_DIR/research-state.json"
LOG_DIR="$WATCH_DIR/logs"
TODAY="$(date +%Y-%m-%d)"
STAMP="$(date +%Y-%m-%dT%H:%M:%S%z)"
LOG="$LOG_DIR/research-$TODAY.log"
REPORT="$WATCH_DIR/reports/research-$TODAY.md"

export HERDR_ENV=0
export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/go/bin:/usr/bin:/bin:/usr/sbin:/sbin"

DRY_RUN=0
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=1
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

mkdir -p "$LOG_DIR" "$WATCH_DIR/reports"

# 研究线也有自己的开关，并服从主开关 state.json。
if [[ "$(jq -r '.enabled // true' "$STATE")" != "true" ]]; then
  log "research-state.json 里 enabled=false，退出"
  exit 0
fi
MAIN_STATE="$WATCH_DIR/state.json"
if [[ -f "$MAIN_STATE" && "$(jq -r '.enabled // true' "$MAIN_STATE")" != "true" ]]; then
  log "主开关 state.json enabled=false，退出"
  exit 0
fi

mapfile -t FOCUSES < <(uw_cfg '.modules.research.focuses[]?' 2>/dev/null)
(( ${#FOCUSES[@]} )) || FOCUSES=("frontend" "backend-maa" "tooling-security")
MAX_TURNS="$(uw_cfg '.budgets.research.maxTurns // 60')"
MAX_BUDGET="$(uw_cfg '.budgets.research.maxBudgetUsd // 2')"
FOCUS_INDEX="$(jq -r '.focusIndex // 0' "$STATE")"
FOCUS="${FOCUSES[$((FOCUS_INDEX % ${#FOCUSES[@]}))]}"
NEXT_INDEX=$((FOCUS_INDEX + 1))


# Module gate: a disabled profile module must not run even when invoked manually.
if [[ "$(uw_cfg 'if .modules.research.enabled == null then true else .modules.research.enabled end')" != "true" ]]; then
  log "profile 中 modules.research.enabled=false，退出"
  exit 0
fi

log "=== research watch ${TODAY}（focus=${FOCUS}，dry-run=${DRY_RUN}） ==="

WORKSPACE_LABEL="$(uw_cfg .herdr.workspace)"
TAB_LABEL="$(uw_cfg .herdr.tabs.research)"
AGENT="$(uw_cfg .herdr.agentPrefix)-research"
SETTINGS="$UW_GENERATED/settings/research-settings.json"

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
  printf '  · 焦点 %s，agent %s，报告写到 %s\n' "$FOCUS" "$AGENT" "$REPORT"
  exit 0
fi

PANE="$(herdr pane list --workspace "$WS_ID" | jq -r --arg tab "$TAB_ID" \
  '.result.panes[] | select(.tab_id==$tab) | .pane_id' | head -1)"
[[ -n "$PANE" ]] || { log "ERROR: tab $TAB_ID 没有 pane"; exit 1; }

AGENT_STATUS="$(herdr agent get "$AGENT" 2>/dev/null | jq -r '.result.agent.agent_status // empty' || true)"
if [[ "$AGENT_STATUS" == "working" ]]; then
  log "上一轮研究还在跑，跳过本轮"
  exit 0
fi
if [[ "$AGENT_STATUS" == "blocked" ]]; then
  log "研究 agent 卡在权限对话框，跳过本轮"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "技术研究需要处理" --body "打开 $TAB_LABEL" --sound request || true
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

APPEND_PROMPT="$(uw_cfg '.modules.research.appendPrompt // ""')"
if [[ -n "$APPEND_PROMPT" && "$APPEND_PROMPT" != /* ]]; then APPEND_PROMPT="$UW_PROFILE_HOME/$APPEND_PROMPT"; fi
PROMPT="请读取并执行 $UW_TOOL_ROOT/prompts/research.md。本轮参数：
- 焦点：${FOCUS}
- 日期：${TODAY}
- 报告：${REPORT}
- facts：$UW_GENERATED/facts.md
${APPEND_PROMPT:+- 项目补充指令：$APPEND_PROMPT}
- 状态：${STATE}
- 先读完整 prompts/research.md，再执行；只读，只写研究报告/状态；不安装、不改代码。
"
RUN_STATUS=ok
if ! herdr agent prompt "$AGENT" "$PROMPT" --wait --timeout 1800000 >>"$LOG" 2>&1; then
  log "研究 agent 结束但状态非 done"
  RUN_STATUS=partial
fi

if [[ ! -f "$REPORT" ]]; then
  REPORT="$(ls -t "$WATCH_DIR"/reports/research-*.md 2>/dev/null | head -1 || true)"
fi

PROPOSALS=0
if [[ -n "${REPORT:-}" && -f "$REPORT" ]]; then
  PROPOSALS=$(grep -cE '^### .*(adopt-candidate|research)' "$REPORT" || true)
  log "报告：${REPORT}（提案 ${PROPOSALS:-0} 条）"
  bash "$UW_TOOL_ROOT/bin/notify.sh" "技术研究 ${TODAY}" \
    --body "焦点 ${FOCUS}；提案 ${PROPOSALS:-0} 条" --sound request || true
else
  log "未生成研究报告"
  RUN_STATUS=failed
  bash "$UW_TOOL_ROOT/bin/notify.sh" "技术研究未生成报告" --body "查看 $TAB_LABEL" --sound request || true
fi

# Only advance the focus rotation when the round actually produced a report.
if [[ "$RUN_STATUS" == "ok" ]]; then
  jq --arg ts "$STAMP" --arg report "${REPORT:-}" --arg focus "$FOCUS" --arg status "$RUN_STATUS" \
    --argjson next "$NEXT_INDEX" \
    '.lastRun = {at: $ts, status: $status, focus: $focus, report: $report} | .focusIndex = $next' \
    "$STATE" > "$STATE.tmp"
else
  jq --arg ts "$STAMP" --arg report "${REPORT:-}" --arg focus "$FOCUS" --arg status "$RUN_STATUS" \
    '.lastRun = {at: $ts, status: $status, focus: $focus, report: $report}' \
    "$STATE" > "$STATE.tmp"
fi
if ! jq -e . "$STATE.tmp" >/dev/null 2>&1; then
  log "ERROR: state.json 序列化失败，保留原文件"; rm -f "$STATE.tmp"
elif ! mv "$STATE.tmp" "$STATE"; then
  log "ERROR: state.json 替换失败"; rm -f "$STATE.tmp"
fi
if [[ "$RUN_STATUS" != "ok" ]]; then
  log "研究结束：status=${RUN_STATUS}（焦点未推进）"
fi

log "=== done ==="
