#!/opt/homebrew/bin/bash
# Scheduled health check: run status.sh, summarize pending items, and notify on
# changes/failures. Deduplicates by digest so the same pending item does not
# ping every 6 hours; sends a reminder at most once per day.
#
# Usage:
#   bash bin/status-watch.sh            # check + notify if needed
#   bash bin/status-watch.sh --dry-run  # print decision, no notify/state write

set -uo pipefail

export PATH="/opt/homebrew/bin:/opt/homebrew/sbin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"
BASE_REF="$(uw_base_ref)"

LOG="$WATCH_DIR/logs/status-watch-$TODAY.log"
ALERT_STATE="$WATCH_DIR/.status-alert.json"
LOCK="$WATCH_DIR/.status-alert.lock"
mkdir -p "$WATCH_DIR/logs"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1
if [[ "$(uw_cfg 'if .modules.statusWatch.enabled == null then true else .modules.statusWatch.enabled end')" != "true" ]]; then
  log "profile 中 modules.statusWatch.enabled=false，退出"
  exit 0
fi

if ! mkdir "$LOCK" 2>/dev/null; then
  log "已有 status-watch 在运行，退出"
  exit 0
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

STATUS_OUT="$(bash "$DIR/status.sh" 2>&1)"
RC=$?
PENDING_OUT="$(bash "$DIR/pending.sh" 2>/dev/null)"

count_section() {
  local start="$1" end="${2:-}"
  awk -v s="$start" -v e="$end" '
    $0 == s { on = 1; next }
    e != "" && $0 == e { on = 0 }
    on && /^  - / { n++ }
    END { print n + 0 }
  ' <<< "$PENDING_OUT"
}

REVIEW="$(count_section '待决定（review 尚无裁决）' '待实施（最新裁决为 apply）')"
APPLY="$(count_section '待实施（最新裁决为 apply）' "待合并（status=ok 且尚未进入 ${BASE_REF}）")"
MERGE="$(count_section "待合并（status=ok 且尚未进入 ${BASE_REF}）")"
REASONS="$(printf '%s\n' "$STATUS_OUT" | grep -E '^(WARN|FAIL)' | head -4 | tr '\n' '；' | cut -c1-180)"
# Digest input must be stable across runs. Strip wall clock, relative ages and
# absolute dates; otherwise every 6h check looks like a new alert.
stable_reasons() {
  printf '%s' "$1" | sed -E \
    -e 's/[0-9]{2}:[0-9]{2}:[0-9]{2}//g' \
    -e 's/[0-9]+ (秒|分钟|小时|天)前//g' \
    -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}//g' \
    -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.+Z-]+//g' \
    -e 's/ +/ /g' \
    -e 's/^ //; s/ $//'
}
DIGEST_REASONS="$(stable_reasons "$REASONS")"

TITLE_PREFIX="$(uw_cfg '.notifications.statusTitle // .notifications.titlePrefix // "上游维护"')"
if (( RC == 2 )); then
  LABEL="FAIL"
  TITLE="$TITLE_PREFIX FAIL"
elif (( RC == 1 )); then
  LABEL="WARN"
  TITLE="$TITLE_PREFIX WARN"
elif (( REVIEW + APPLY + MERGE > 0 )); then
  LABEL="PENDING"
  TITLE="$TITLE_PREFIX 有待办"
else
  LABEL="OK"
  TITLE="$TITLE_PREFIX"
fi

ALERT=0
(( RC != 0 || REVIEW + APPLY + MERGE > 0 )) && ALERT=1
DIGEST="$(printf '%s\n%s\n%s\n%s\n%s\n' "$RC" "$REVIEW" "$APPLY" "$MERGE" "$DIGEST_REASONS" | shasum -a 256 | awk '{print $1}')"

PREV_DIGEST=""
PREV_STATUS=""
PREV_ALERTED="false"
PREV_NOTIFIED=0
if [[ -f "$ALERT_STATE" ]]; then
  PREV_DIGEST="$(jq -r '.lastDigest // ""' "$ALERT_STATE" 2>/dev/null || true)"
  PREV_STATUS="$(jq -r '.lastStatus // ""' "$ALERT_STATE" 2>/dev/null || true)"
  PREV_ALERTED="$(jq -r '.alerted // false' "$ALERT_STATE" 2>/dev/null || echo false)"
  PREV_NOTIFIED="$(jq -r '.notifiedAt // 0' "$ALERT_STATE" 2>/dev/null || echo 0)"
fi
[[ "$PREV_NOTIFIED" =~ ^[0-9]+$ ]] || PREV_NOTIFIED=0
NOW="$(date +%s)"

SHOULD_NOTIFY=0
if (( ALERT )); then
  if [[ "$DIGEST" != "$PREV_DIGEST" ]]; then
    SHOULD_NOTIFY=1
  elif [[ "$PREV_ALERTED" != "true" ]]; then
    SHOULD_NOTIFY=1
  elif (( NOW - PREV_NOTIFIED >= 86400 )); then
    SHOULD_NOTIFY=1
  fi
fi

if (( DRY )); then
  printf 'status-watch: rc=%s label=%s review=%s apply=%s merge=%s alert=%s notify=%s\n' \
    "$RC" "$LABEL" "$REVIEW" "$APPLY" "$MERGE" "$ALERT" "$SHOULD_NOTIFY"
  printf 'reasons: %s\n' "$REASONS"
  printf 'digest: %s\n' "$DIGEST"
  exit 0
fi

if (( ALERT )); then
  if (( SHOULD_NOTIFY )); then
    BODY="待决定 ${REVIEW}，待实施 ${APPLY}，待合并 ${MERGE}"
    [[ -n "$REASONS" ]] && BODY="${BODY}；$REASONS"
    if bash "$DIR/notify.sh" "$TITLE" --body "$BODY" --sound request >>"$LOG" 2>&1; then
      log "发送告警 ${LABEL}：review=$REVIEW apply=$APPLY merge=$MERGE"
      NOTIFIED_AT="$NOW"
      NOTIFY_OK=1
    else
      log "WARN: 告警发送失败（${LABEL}），保持 alerted=false 以便重试"
      NOTIFIED_AT="$PREV_NOTIFIED"
      NOTIFY_OK=0
    fi
  else
    log "状态未变化，跳过通知（${LABEL}）"
    NOTIFIED_AT="$PREV_NOTIFIED"
  fi
  jq -n --arg d "$DIGEST" --arg s "$LABEL" --argjson n "$NOTIFIED_AT" \
    --argjson ok "${NOTIFY_OK:-1}" \
    '{lastDigest:$d,lastStatus:$s,alerted:($ok==1),notifiedAt:$n}' > "$ALERT_STATE.tmp"
  if mv "$ALERT_STATE.tmp" "$ALERT_STATE"; then :; else
    log "WARN: 无法写入 $ALERT_STATE"; rm -f "$ALERT_STATE.tmp"
  fi
else
  if [[ "$PREV_ALERTED" == "true" ]]; then
    bash "$DIR/notify.sh" "$TITLE_PREFIX 已恢复" --body "status.sh 当前为 OK" --sound none || true
    log "状态恢复，已通知"
  else
    log "状态 OK"
  fi
  jq -n '{lastDigest:"",lastStatus:"ok",alerted:false,notifiedAt:0}' > "$ALERT_STATE.tmp" \
    && mv "$ALERT_STATE.tmp" "$ALERT_STATE"
fi

exit 0
