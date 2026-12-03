#!/opt/homebrew/bin/bash
# Show what actually needs a human: pending review items, queued applies,
# stale apply decisions and branches that are not on the base ref yet.
# Read-only. Safe to run at any time.

set -uo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"
REMOTE="$(uw_git_remote)"
BASE="$(uw_git_base)"
BASE_REF="$(uw_base_ref)"
BRANCH_PREFIX="$(uw_branch_prefix)"


seen="$(mktemp -t upstream-pending)"
trap 'rm -f "$seen"' EXIT

review_count=0
apply_count=0
merge_count=0

printf '待决定（review 尚无裁决）\n'
show_review() {
  local target="$1" version="$2"
  [[ -n "$target" && -n "$version" ]] || return 0
  # A proposal for a target that left the watchlist is obsolete, not pending.
  target_known "$target" || return 0
  decision_exists "$target" "$version" && return 0
  decision_seen_any "$target" "$version" && return 0
  grep -qF "${target}|${version}" "$seen" 2>/dev/null && return 0
  printf '%s|%s\n' "$target" "$version" >> "$seen"
  printf '  - %s %s\n' "$target" "$version"
  printf '    bash %s/bin/decide.sh %s %s Y "同意"\n' "$UW_TOOL_ROOT" "$target" "$version"
  review_count=$((review_count + 1))
}

report="$(latest_report)"
if [[ -n "$report" ]]; then
  while IFS=$'\t' read -r raw_target version raw; do
    [[ -n "$raw_target" ]] || continue
    show_review "$(resolve_target "$raw_target")" "$version"
  done < <(review_tsv "$report")
fi
while IFS=$'\t' read -r target version action reason; do
  [[ -n "$target" ]] || continue
  case "$action" in
    review|'') show_review "$(resolve_target "$target")" "$version" ;;
  esac
done < <(proposal_tsv)
[[ $review_count -eq 0 ]] && printf '  无\n'

printf '\n待实施（最新裁决为 apply）\n'
if [[ "$(jq -r '.autoApply // false' "$STATE" 2>/dev/null)" != "true" ]]; then
  printf '  注意：autoApply=false，apply 不会自动执行\n'
fi
while IFS=$'\t' read -r target version action date; do
  [[ "$action" == "apply" ]] || continue
  eco="$(target_ecosystem "$target")"
  if is_deny_target "$target" || [[ "$eco" == "external" ]]; then
    printf '  - %s %s  （manual：pinned/external，不走自动 apply）\n' "$target" "$version"
    printf '    bash %s/bin/decide.sh %s %s manual "已人工处理"\n' "$UW_TOOL_ROOT" "$target" "$version"
  elif record_status "$target" "$version"; then
    printf '  - %s %s  （陈旧：已实施，decisions 行未回写 done）\n' "$target" "$version"
  else
    printf '  - %s %s  （排队）\n' "$target" "$version"
  fi
  apply_count=$((apply_count + 1))
done < <(latest_decision_tsv)
[[ $apply_count -eq 0 ]] && printf '  无\n'

printf '\n待合并（status=ok 且尚未进入 %s）\n' "$BASE_REF"
while IFS=$'\t' read -r branch detail; do
  [[ -n "$branch" ]] || continue
  if ! git -C "$ROOT" rev-parse --verify --quiet "refs/remotes/$REMOTE/$branch" >/dev/null; then
    printf '  - %s  （远端分支不存在）\n' "$branch"
    merge_count=$((merge_count + 1))
    continue
  fi
  if git -C "$ROOT" merge-base --is-ancestor "$REMOTE/$branch" "$BASE_REF" 2>/dev/null; then
    continue
  fi
  skipped=""
  held=""
  held_cmds=""
  for pair in $detail; do
    t="${pair%%|*}"
    v="${pair#*|}"
    act="$(decision_action "$t" "$v")"
    case "$act" in
      ignore|manual|superseded|done|watch) skipped="$skipped ${t}(${act})" ;;
    esac
    if is_visual_target "$t" && ! visual_ok "$t" "$v"; then
      held="$held ${t}(${v})"
      held_cmds="${held_cmds}    bash ${UW_TOOL_ROOT}/bin/decide.sh ${t} ${v} V \"已检查\"
"
    fi
  done
  display="${detail//|/ }"
  display="${display# }"
  held="${held# }"
  skipped="${skipped# }"
  if [[ -n "$skipped" ]]; then
    printf '  - %s  （裁决跳过：%s）\n' "$branch" "$skipped"
  elif [[ -n "$held" ]]; then
    printf '  - %s  （需要视觉确认：%s）\n' "$branch" "$held"
    printf '%s' "$held_cmds"
  else
    printf '  - %s  （%s）\n' "$branch" "$display"
  fi
  merge_count=$((merge_count + 1))
done < <(record_tsv | awk -F'\t' '$3=="ok" { if (!($4 in seen)) { order[++n]=$4; seen[$4]=1 } detail[$4]=detail[$4] " " $1 "|" $2 } END { for (i=1;i<=n;i++) print order[i] "\t" detail[order[i]] }')
[[ $merge_count -eq 0 ]] && printf '  无\n'

exit 0
