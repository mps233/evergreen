#!/opt/homebrew/bin/bash
# Turn confirmed chat replies into decisions.
#
# The watch agents cannot write decisions.md (guard-enforced). When the human
# answers in a watch session, the agent writes reports/decisions-reply-*.md
# instead. This script is the trusted relay: it validates each line against the
# profile and the existing proposals, then appends through the same rules as
# decide.sh.
#
# Usage: consume-replies.sh [--dry-run]

set -euo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/common.sh
source "$TOOL_ROOT/bin/lib/common.sh"

DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1

LOG="$UW_LOGS/replies-$TODAY.log"
mkdir -p "$UW_LOGS" "$UW_REPORTS/archive"
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }

shopt -s nullglob
FILES=("$UW_REPORTS"/decisions-reply-*.md)
(( ${#FILES[@]} )) || { exit 0; }

ACTION_RE='^(y|n|w|m|apply|ignore|watch|manual|visual-ok)$'
appended=0
skipped=0

mapfile -t KNOWN < <(jq -r '.targets | keys[]' "$UW_PROFILE_JSON" 2>/dev/null)

known_target() {
  local t="$1" k
  for k in "${KNOWN[@]}"; do [[ "$k" == "$t" ]] && return 0; done
  return 1
}

for f in "${FILES[@]}"; do
  [[ -f "$f" ]] || continue
  consumed_any=0
  # Format: - <target> | <version> | <action> [| <reason>]
  while IFS= read -r line; do
    [[ "$line" =~ ^-[[:space:]] ]] || continue
    IFS='|' read -r c_target c_version c_action c_reason <<< "${line#- }"
    for v in c_target c_version c_action; do
      printf -v "$v" '%s' "$(printf '%s' "${!v}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    done
    c_reason="$(printf '%s' "${c_reason:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    [[ -n "$c_target" && -n "$c_version" && -n "$c_action" ]] || continue
    [[ "$c_version" =~ ^[A-Za-z0-9._+~^-]+$ ]] || { log "跳过非法版本：$c_target ${c_version}"; skipped=$((skipped+1)); continue; }

    if ! known_target "$c_target"; then
      log "跳过未知 target：${c_target}"
      skipped=$((skipped+1))
      continue
    fi

    lower_action="$(printf '%s' "$c_action" | tr '[:upper:]' '[:lower:]')"
    if ! [[ "$lower_action" =~ $ACTION_RE ]]; then
      log "跳过未知动作：${c_action}（${c_target}）"
      skipped=$((skipped+1))
      continue
    fi
    case "$lower_action" in
      y|apply) mapped=apply ;;
      n|ignore) mapped=ignore ;;
      w|watch) mapped=watch ;;
      m|manual) mapped=manual ;;
      *) mapped=visual-ok ;;
    esac

    # A reply may only confirm a version that was actually proposed for it.
    proposed="$(proposal_version "$c_target" || true)"
    report_v="$(report_review_version "$c_target" || true)"
    if [[ "$c_version" != "$proposed" && "$c_version" != "$report_v" ]]; then
      log "跳过未提案版本：${c_target} ${c_version}（提案=${proposed:-无} 报告=${report_v:-无}）"
      skipped=$((skipped+1))
      continue
    fi

    if decision_exists "$c_target" "$c_version"; then
      skipped=$((skipped+1))
      continue
    fi

    if [[ "$mapped" == "apply" ]]; then
      eco="$(target_ecosystem "$c_target")"
      if is_deny_target "$c_target" || [[ "$eco" == "external" ]]; then
        log "跳过 pinned/external：${c_target}（应记 manual）"
        skipped=$((skipped+1))
        continue
      fi
    fi

    reason="${c_reason:-会话确认}"
    reason="${reason//|/／}"
    reason="${reason//$'\n'/ }"
    entry="- ${TODAY} | ${c_target} | ${c_version} | ${mapped} | ${reason}（会话转记）"

    if (( DRY )); then
      printf '%s\n' "$entry"
    else
      mkdir -p "$(dirname "$UW_DECISIONS")"
      printf '%s\n' "$entry" >> "$UW_DECISIONS"
      log "已转记：${c_target} ${c_version} ${mapped}"
    fi
    appended=$((appended+1))
    consumed_any=1
  done < "$f"

  if (( ! DRY )) && (( consumed_any )); then
    mv "$f" "$UW_REPORTS/archive/$(basename "$f" .md)-consumed-$(date +%H%M%S).md"
  fi
done

(( DRY )) || log "会话转记完成：新增 ${appended}，跳过 ${skipped}"
exit 0
