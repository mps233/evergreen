#!/opt/homebrew/bin/bash
# Operator-interface regression tests (decide / pending / notify / clean).
# Runs in a temp runtime; never touches the live decisions.md.

set -uo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP="$(mktemp -d -t uw-selftest)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/runtime/reports"
export UW_PROFILE_JSON="$TOOL_ROOT/profiles/examples/la-pluma.json"
export UW_PROJECT_ROOT="$TOOL_ROOT"
export UW_RUNTIME_ROOT="$TMP/runtime"
export UW_REPORTS="$TMP/runtime/reports"
export UW_STATE="$TMP/runtime/state.json"
export UW_DECISIONS="$TMP/runtime/decisions.md"
export UW_LOGS="$TMP/runtime/logs"
export UW_PARTIALS="$TMP/runtime/partials"
export UW_WORKTREES="$TMP/runtime/worktrees"
export UW_MERGE_WT="$TMP/runtime/merge-worktree"
export UW_ROLLBACK_WT="$TMP/runtime/rollback-worktree"
export UW_CACHE="$TMP/runtime/cache"
export UW_GENERATED="$TMP/runtime/generated"
export UW_LOCKS="$TMP/runtime/locks"
export UW_SLUG="la-pluma"
export UW_TOOL_ROOT="$TOOL_ROOT"
export UPSTREAM_DECISIONS_FILE="$TMP/runtime/decisions.md"
export UPSTREAM_REPORTS_DIR="$TMP/runtime/reports"
export UPSTREAM_PROPOSAL_DIR="$TMP/runtime"

TODAY="$(date +%F)"
printf '%s\n' '- lucide | 1.81.0 | review | 建议 Y' > "$TMP/runtime/decisions-proposed-$TODAY.md"
printf '%s\n' '### vite 8.3.8 → 8.4.0 — adopt（S） | review |' > "$TMP/runtime/reports/$TODAY.md"
printf '{"enabled":true,"autoApply":false,"autoMergeToMain":false,"lastRun":{},"targets":{}}\n' > "$TMP/runtime/state.json"

PINNED_TARGET="$(jq -r '.policy.denyAutoApply[0] // "pinned-tool"' "$UW_PROFILE_JSON")"
PASS=0; FAIL=0
pass() { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }
ok_run() { local l="$1"; shift; if "$@" >/dev/null 2>&1; then pass; else bad "$l"; fi; }
fail_run() { local l="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$l"; else pass; fi; }
has() { local l="$1" f="$2" n="$3"; if grep -qF "$n" "$f" 2>/dev/null; then pass; else bad "$l"; fi; }

ok_run 'decide lucide Y' "$TOOL_ROOT/bin/decide.sh" lucide Y "同意"
has 'proposal version' "$UW_DECISIONS" '| lucide | 1.81.0 | apply |'
ok_run 'decide vite Y' "$TOOL_ROOT/bin/decide.sh" vite Y "同意"
has 'report version' "$UW_DECISIONS" '| vite | 8.4.0 | apply |'
ok_run 'decide N' "$TOOL_ROOT/bin/decide.sh" vite 8.4.0 N "不升"
has 'N->ignore' "$UW_DECISIONS" '| vite | 8.4.0 | ignore |'
ok_run 'decide V' "$TOOL_ROOT/bin/decide.sh" lucide 1.82.0 V "已检查"
has 'V->visual-ok' "$UW_DECISIONS" '| lucide | 1.82.0 | visual-ok |'
ok_run 'decide M' "$TOOL_ROOT/bin/decide.sh" "$PINNED_TARGET" 6.23.2 M "已处理"
has 'M->manual' "$UW_DECISIONS" "| $PINNED_TARGET | 6.23.2 | manual |"
fail_run 'pinned apply refused' "$TOOL_ROOT/bin/decide.sh" "$PINNED_TARGET" 6.23.2 apply
fail_run 'unknown target refused' "$TOOL_ROOT/bin/decide.sh" nope Y

BEFORE="$(wc -l < "$UW_DECISIONS")"
ok_run 'decide --dry-run' "$TOOL_ROOT/bin/decide.sh" lucide 1.99.0 W "dry" --dry-run
AFTER="$(wc -l < "$UW_DECISIONS")"
[[ "$BEFORE" == "$AFTER" ]] && pass || bad '--dry-run wrote decisions'

ok_run 'notify dry-run' "$TOOL_ROOT/bin/notify.sh" "测试" --body "x" --dry-run

# vite 8.4.0 was decided above; add an undecided review item for the pending check.
printf '%s\n' '### react 19.3.1 → 19.5.0 — adopt（S） | review |' >> "$UW_REPORTS/$TODAY.md"
PENDING="$(bash "$TOOL_ROOT/bin/pending.sh" 2>/dev/null)"
printf '%s' "$PENDING" | grep -q 'react 19.5.0' && pass || bad 'pending missing review'
printf '%s' "$PENDING" | grep -q 'vite 8.4.0' && bad 'pending shows decided vite' || pass
printf '%s' "$PENDING" | grep -q '<watchlist target key>' && bad 'pending parsed template' || pass

CLEAN="$TMP/runtime/clean.md"
printf '%s\n' '- 2026-01-01 | lucide | 1.80.0 | apply | old' '- 2026-01-02 | lucide | 1.81.0 | done | merged' > "$CLEAN"
ok_run 'clean --apply' env UPSTREAM_DECISIONS_FILE="$CLEAN" "$TOOL_ROOT/bin/clean-decisions.sh" --apply
has 'superseded old apply' "$CLEAN" '| lucide | 1.80.0 | superseded |'

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0 ? 1 : 0))
