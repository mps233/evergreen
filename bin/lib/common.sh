#!/opt/homebrew/bin/bash
# Shared read-only helpers for status / pending / decide.
# Sourced, not executed. Does not change the caller's shell options.

# Resolve the active project profile. The caller may pre-set UW_* (tests) or
# UPSTREAM_WATCH_PROJECT / UPSTREAM_WATCH_PROFILE.
# The tool context defines uw_* helpers; source it when not already loaded.
if ! declare -F uw_ensure_runtime >/dev/null 2>&1; then
  _common_dir="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=context.sh
  source "$_common_dir/context.sh"
fi
if [[ -z "${UW_PROFILE_JSON:-}" ]]; then
  uw_load_profile
fi
uw_ensure_runtime

ROOT="$UW_PROJECT_ROOT"
WATCH_DIR="$UW_RUNTIME_ROOT"
REPORTS="${UPSTREAM_REPORTS_DIR:-$UW_REPORTS}"
STATE="$UW_STATE"
DECISIONS="${UPSTREAM_DECISIONS_FILE:-$UW_DECISIONS}"
PROPOSAL_DIR="${UPSTREAM_PROPOSAL_DIR:-$REPORTS}"
TARGETS="$UW_RUNTIME_ROOT/targets.json"
GROUPS_FILE="$UW_RUNTIME_ROOT/groups.json"
VISUAL_FILE="$UW_RUNTIME_ROOT/visual-hold.json"
TODAY="$(date +%F)"

# Keep in sync with classify.sh / apply.sh; profile-driven deny list.
mapfile -t DENY_TARGETS < <(jq -r '.policy.denyAutoApply[]?' "$UW_PROFILE_JSON" 2>/dev/null)

target_ecosystem() {
  jq -r --arg t "$1" '.[$t].ecosystem // "unknown"' "$TARGETS" 2>/dev/null
}

target_known() {
  jq -e --arg t "$1" 'has($t)' "$TARGETS" >/dev/null 2>&1
}

is_deny_target() {
  local t="$1" d
  for d in "${DENY_TARGETS[@]}"; do
    [[ "$t" == "$d" ]] && return 0
  done
  return 1
}

is_visual_target() {
  local t="$1" v
  while IFS= read -r v; do
    [[ -n "$v" ]] || continue
    [[ "$t" == "$v" ]] && return 0
  done < <(jq -r '.[]?' "$VISUAL_FILE" 2>/dev/null)
  return 1
}

# Latest decision action for an exact target+version (any action).
decision_action() {
  local target="$1" version="$2"
  awk -F'|' -v t="$target" -v v="$version" '
    /^- / {
      for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i);
      if ($2 == t && $3 == v) a = $4;
    }
    END { print a }
  ' "$DECISIONS" 2>/dev/null
}

visual_ok() {
  [[ "$(decision_action "$1" "$2")" == "visual-ok" ]]
}

# Accept "egoist/mygo" / "@scope/pkg" style report headings and map them to the
# target key registered in targets.json.
resolve_target() {
  local t="$1" base hit
  if target_known "$t"; then printf '%s\n' "$t"; return 0; fi
  base="${t##*/}"
  if target_known "$base"; then printf '%s\n' "$base"; return 0; fi
  hit="$(jq -r --arg b "$base" '
    to_entries[]
    | select((.value.package // "") | split("/") | last == $b)
    | .key
  ' "$TARGETS" 2>/dev/null | head -1)"
  if [[ -n "$hit" ]]; then printf '%s\n' "$hit"; else printf '%s\n' "$t"; fi
}

# Latest decision per target: target <TAB> version <TAB> action <TAB> date
latest_decision_tsv() {
  awk -F'|' '
    /^- / {
      for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i);
      d = $1; sub(/^-[ \t]*/, "", d);
      t = $2; v = $3; a = $4;
      if (t != "" && a ~ /^(apply|watch|ignore|done|manual|superseded|visual-ok)$/) {
        out[t] = t "\t" v "\t" a "\t" d;
      }
    }
    END { for (k in out) print out[k] }
  ' "$DECISIONS" 2>/dev/null | sort
}

# Any recorded decision for this exact target and version, even if a later
# decision names a different version: an old proposal must not resurface as
# pending once its version has been decided.
decision_seen_any() {
  local target="$1" version="$2"
  local file="${DECISIONS:-$UW_DECISIONS}"
  [[ -n "$file" && -f "$file" ]] || return 1
  grep -qF "| $target | $version |" "$file" 2>/dev/null
}

decision_exists() {
  local target="$1" version="$2"
  latest_decision_tsv | awk -F'\t' -v t="$target" -v v="$version" '
    $1 == t && $2 == v { found = 1 }
    END { exit(found ? 0 : 1) }
  '
}

latest_report() {
  ls -t "$REPORTS"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].md 2>/dev/null | head -1
}

# Review headings from a main report: target <TAB> version <TAB> raw heading
review_tsv() {
  local report="$1"
  [[ -f "$report" ]] || return 0
  # Python: BSD awk cannot split the Chinese parentheses in report headings.
  python3 - "$report" <<'PY'
import re, sys
for line in open(sys.argv[1], encoding='utf-8', errors='replace'):
    line = line.rstrip('\n')
    if not line.startswith('### ') or '| review |' not in line:
        continue
    body = line[4:].strip()
    target = body.split()[0]
    version = ''
    # The new version is the last parenthesised x.y.z ("… → c0ba7e6（2.4.2）").
    for inner in re.findall(r'[（(]([^）)]*)[）)]', body):
        m = re.search(r'[0-9]+(?:\.[0-9]+)+', inner)
        if m:
            version = m.group(0)
    if not version:
        m = re.search(r'→\s*(\S+)', body)
        version = m.group(1) if m else ''
        version = re.sub(r'[（(].*$', '', version)
        version = version.strip('（）()→—,;')
    print(f'{target}\t{version}\t{body}')
PY
}

# Latest proposal per target across all proposal files:
# target <TAB> version <TAB> action <TAB> reason
proposal_tsv() {
  local f
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    awk -F'|' '
      {
        if ($0 ~ /<!--/) incomment = 1;
        if (!incomment && $0 ~ /^- /) {
          for (i = 1; i <= NF; i++) gsub(/^[ \t]+|[ \t]+$/, "", $i);
          t = $1; sub(/^-[ \t]*/, "", t);
          v = $2; a = $3; r = $4;
          if (t != "" && v != "" && t !~ /[<>]/ && v !~ /[<>]/) {
            out[t] = t "\t" v "\t" a "\t" r;
          }
        }
        if ($0 ~ /-->/) incomment = 0;
      }
      END { for (k in out) print out[k] }
    ' "$f"
  done < <(ls -tr "$PROPOSAL_DIR"/decisions-proposed-*.md 2>/dev/null) \
    | awk -F'\t' '{ last[$1] = $0 } END { for (k in last) print last[k] }' \
    | sort
}

proposal_version() {
  local target="$1"
  proposal_tsv | awk -F'\t' -v t="$target" '$1 == t { v = $2 } END { print v }'
}

# Version from the latest report's review heading for a target.
report_review_version() {
  local want="$1" t v raw
  while IFS=$'\t' read -r t v raw; do
    [[ -n "$t" ]] || continue
    if [[ "$(resolve_target "$t")" == "$want" ]]; then
      printf '%s\n' "$v"
      return 0
    fi
  done < <(review_tsv "$(latest_report)")
  return 1
}

# Machine-readable apply records: target <TAB> version <TAB> status <TAB> branch <TAB> file
record_tsv() {
  local f
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    jq -r --arg file "$(basename "$f")" '
      (.targets // [])[] as $t
      | [$t, ((.versions // {})[$t] // (.version // "")), (.status // ""), (.branch // ""), $file]
      | @tsv
    ' "$f" 2>/dev/null
  done < <(ls -t "$REPORTS"/apply-*.json 2>/dev/null)
}

record_status() {
  local target="$1" version="$2"
  record_tsv | awk -F'\t' -v t="$target" -v v="$version" '
    $1 == t && $2 == v && ($3 == "ok" || $3 == "merged") { found = 1 }
    END { exit(found ? 0 : 1) }
  '
}

age_seconds() {
  local ts="$1"
  [[ -n "$ts" ]] || return 0
  python3 - "$ts" <<'PY'
import sys
from datetime import datetime, timezone

s = sys.argv[1]
for fmt in ("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d %H:%M:%S"):
    try:
        d = datetime.strptime(s, fmt)
        if d.tzinfo is None:
            d = d.replace(tzinfo=timezone.utc)
        print(int(datetime.now(timezone.utc).timestamp() - d.timestamp()))
        break
    except Exception:
        continue
PY
}

file_age_seconds() {
  local p="$1" m
  [[ -e "$p" ]] || return 0
  m="$(stat -f %m "$p" 2>/dev/null || echo 0)"
  [[ "$m" == "0" ]] && return 0
  echo $(( $(date +%s) - m ))
}

human_age() {
  local s="$1"
  if [[ -z "$s" ]]; then echo "?"; return; fi
  if (( s < 60 )); then echo "${s} 秒前"
  elif (( s < 3600 )); then echo "$((s / 60)) 分钟前"
  elif (( s < 86400 )); then echo "$((s / 3600)) 小时前"
  else echo "$((s / 86400)) 天前"; fi
}

ts_clock() {
  local ts="$1"
  [[ -n "$ts" ]] || { echo "?"; return; }
  local clock="${ts#*T}"
  if [[ "$clock" == "$ts" ]]; then
    echo "$ts"
  else
    echo "${clock:0:8}"
  fi
}

file_size() {
  [[ -e "$1" ]] || { echo "-"; return; }
  du -sh "$1" 2>/dev/null | awk '{print $1}'
}
