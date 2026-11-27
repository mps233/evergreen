#!/opt/homebrew/bin/bash
# Human decision entry point. Only a human (or a trusted scheduler) writes decisions.md.
#
# Usage:
#   bash bin/decide.sh <target> <Y|N|W|M|apply|watch|ignore|manual> [理由]
#   bash bin/decide.sh <target> <version> <Y|N|W|M|apply|watch|ignore|manual> [理由]
#   bash bin/decide.sh ... --dry-run
#
# If the version is omitted it is taken from reports/decisions-proposed-*.md
# (written by the watch agent at report time) or from the latest report.
# Y=apply, N=ignore, W=watch, M=manual.

set -euo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/common.sh
source "$DIR/lib/common.sh"

usage() {
  cat >&2 <<EOF
用法：
  bash $0 <target> <Y|N|W|M|V|apply|watch|ignore|manual|visual-ok> [理由]
  bash $0 <target> <version> <Y|N|W|M|V|apply|watch|ignore|manual|visual-ok> [理由]
  bash $0 <target> <version> <action> --dry-run [理由]

版本可省略：会从 reports/decisions-proposed-*.md 或最新报告自动取。
Y=apply  N=ignore  W=watch  M=manual（已人工处理）  V=visual-ok（视觉已确认，放行 merge）
EOF
  exit 2
}

action_of() {
  local a
  a="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$a" in
    y|apply) echo apply ;;
    n|ignore) echo ignore ;;
    w|watch) echo watch ;;
    m|manual) echo manual ;;
    v|visual|visual-ok) echo visual-ok ;;
    *) return 1 ;;
  esac
}

dry_run=0
args=()
for a in "$@"; do
  if [[ "$a" == "--dry-run" ]]; then
    dry_run=1
  else
    args+=("$a")
  fi
done
if (( ${#args[@]} > 0 )); then
  set -- "${args[@]}"
else
  set --
fi

target_raw="${1:-}"
second="${2:-}"
third="${3:-}"
fourth="${4:-}"
[[ -n "$target_raw" && -n "$second" ]] || usage

target="$(resolve_target "$target_raw")"
if ! target_known "$target"; then
  echo "未知 target：${target_raw}（先运行 bin/pending.sh 查看可选项）" >&2
  exit 2
fi

if action_of "$second" >/dev/null 2>&1; then
  action="$(action_of "$second")"
  version="$(proposal_version "$target")"
  if [[ -z "$version" ]]; then
    version="$(report_review_version "$target" || true)"
  fi
  if [[ -z "$version" ]]; then
    echo "没有 ${target} 的待裁决版本；请显式写：$0 ${target} <version> <action>" >&2
    exit 2
  fi
  reason="${third:-人工裁决}"
else
  version="$second"
  action="$(action_of "$third" 2>/dev/null || true)"
  [[ -n "$action" ]] || usage
  reason="${fourth:-人工裁决}"
fi

if [[ ! "$version" =~ ^[A-Za-z0-9._+~^-]+$ ]]; then
  echo "版本格式不合法：${version}" >&2
  exit 2
fi

if [[ "$action" == "apply" ]]; then
  eco="$(target_ecosystem "$target")"
  if is_deny_target "$target" || [[ "$eco" == "external" ]]; then
    echo "${target} 是 pinned/external，不能自动 apply；请用 manual 记录人工处理。" >&2
    exit 2
  fi
fi

reason="${reason//|/／}"
reason="${reason//$'\n'/ }"
line="- $(date +%F) | ${target} | ${version} | ${action} | ${reason}"

if (( dry_run )); then
  printf '%s\n' "$line"
  printf '（dry-run，未写入 decisions.md）\n' >&2
  exit 0
fi

mkdir -p "$(dirname "$DECISIONS")"
printf '%s\n' "$line" >> "$DECISIONS"

printf '已写入 decisions.md：%s %s %s\n' "$target" "$version" "$action"
case "$action" in
  apply)
    printf 'autoApply=true 时，launchd WatchPaths 会在 debounce 后触发 apply → merge。\n'
    ;;
  manual)
    printf 'manual 不会进入 apply；如果它是 external target，请在应用内完成升级。\n'
    ;;
  visual-ok)
    printf 'visual-ok 会让 merge.sh 放行该版本；不会进入 apply。\n'
    ;;
  *)
    printf '%s 不会进入 apply；巡检下一轮会把它当作已裁决。\n' "$action"
    ;;
esac
