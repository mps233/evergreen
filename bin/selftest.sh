#!/opt/homebrew/bin/bash
# Regression tests for the operator interface (decide / pending / clean / visual / notify).
# Runs entirely in a temp directory; never touches the real decisions.md.
# Usage: bash bin/selftest.sh

set -uo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

TMP="$(mktemp -d -t upstream-selftest)"
REPO="/Users/miaopasi/La-pluma"
FAKE_REF=""
cleanup() {
  [[ -n "$FAKE_REF" ]] && git -C "$REPO" update-ref -d "$FAKE_REF" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
export UPSTREAM_DECISIONS_FILE="$TMP/decisions.md"
export UPSTREAM_PROPOSAL_DIR="$TMP"
export UPSTREAM_REPORTS_DIR="$TMP/reports"
REPORTS_TMP="$TMP/reports"
TODAY="$(date +%F)"
mkdir -p "$REPORTS_TMP"

printf '%s\n' '- lucide | 1.81.0 | review | 建议 Y' > "$TMP/decisions-proposed-$TODAY.md"
cat >> "$TMP/decisions-proposed-$TODAY.md" <<'EOF'
<!--
模板示例（不应被解析）：
- <watchlist target key> | <version> | review | 示例
-->
EOF
printf '%s\n' '### vite 8.3.8 → 8.4.0 — adopt（S） | review |' > "$REPORTS_TMP/$TODAY.md"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }
expect_ok() {
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then pass; else bad "$label"; fi
}
expect_fail() {
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then bad "$label"; else pass; fi
}
expect_contains() {
  local label="$1" file="$2" needle="$3"
  if grep -qF "$needle" "$file" 2>/dev/null; then pass; else bad "$label"; fi
}

# 1. 两参数形式从 proposal 自动补版本
expect_ok 'decide lucide Y (proposal auto version)' bash "$DIR/decide.sh" lucide Y "同意"
expect_contains 'proposal version written' "$UPSTREAM_DECISIONS_FILE" '| lucide | 1.81.0 | apply |'

# 2. 两参数形式从最新报告自动补版本
expect_ok 'decide vite Y (report auto version)' bash "$DIR/decide.sh" vite Y "同意"
expect_contains 'report version written' "$UPSTREAM_DECISIONS_FILE" '| vite | 8.4.0 | apply |'

# 3. N / W / M 别名
expect_ok 'decide vite N' bash "$DIR/decide.sh" vite 8.4.0 N "不升"
expect_contains 'N -> ignore' "$UPSTREAM_DECISIONS_FILE" '| vite | 8.4.0 | ignore |'
expect_ok 'decide react W' bash "$DIR/decide.sh" react 19.4.0 W "观察"
expect_contains 'W -> watch' "$UPSTREAM_DECISIONS_FILE" '| react | 19.4.0 | watch |'
expect_ok 'decide MaaCore M' bash "$DIR/decide.sh" MaaCore 6.23.2 M "已人工处理"
expect_contains 'M -> manual' "$UPSTREAM_DECISIONS_FILE" '| MaaCore | 6.23.2 | manual |'

# 4. pinned/external 不能自动 apply
expect_fail 'MaaCore apply refused' bash "$DIR/decide.sh" MaaCore 6.23.2 apply
expect_fail 'unknown target refused' bash "$DIR/decide.sh" nope Y

# 5. --dry-run 不写文件
BEFORE="$(wc -l < "$UPSTREAM_DECISIONS_FILE" | tr -d ' ')"
expect_ok 'decide --dry-run' bash "$DIR/decide.sh" lucide 1.82.0 W "dry" --dry-run
AFTER="$(wc -l < "$UPSTREAM_DECISIONS_FILE" | tr -d ' ')"
if [[ "$BEFORE" == "$AFTER" ]]; then pass; else bad '--dry-run wrote decisions.md'; fi

# 6. pending 展示未裁决的 review 项，并跳过已有裁决的项
printf '%s\n' '### react 19.3.1 → 19.5.0 — adopt（S） | review |' >> "$REPORTS_TMP/$TODAY.md"
PENDING_OUT="$(bash "$DIR/pending.sh" 2>/dev/null)"
if printf '%s' "$PENDING_OUT" | grep -q 'react 19.5.0'; then pass; else bad 'pending missing react review'; fi
if printf '%s' "$PENDING_OUT" | grep -q 'vite 8.4.0'; then bad 'pending shows already-decided vite'; else pass; fi
if printf '%s' "$PENDING_OUT" | grep -q '<watchlist target key>'; then bad 'pending parsed template comment'; else pass; fi

# 7. notify dry-run
expect_ok 'notify --dry-run' bash "$DIR/notify.sh" "测试" --body "通知" --dry-run

# 8. 旧 apply 行清理
CLEAN_DEC="$TMP/clean.md"
printf '%s\n' \
  '- 2026-01-01 | lucide | 1.80.0 | apply | old' \
  '- 2026-01-02 | lucide | 1.81.0 | done | merged' > "$CLEAN_DEC"
expect_ok 'clean-decisions --apply' env UPSTREAM_DECISIONS_FILE="$CLEAN_DEC" bash "$DIR/clean-decisions.sh" --apply
expect_contains 'clean superseded old apply' "$CLEAN_DEC" '| lucide | 1.80.0 | superseded |'

# 9. V -> visual-ok
expect_ok 'decide V' bash "$DIR/decide.sh" lucide 1.99.0 V "已检查"
expect_contains 'V -> visual-ok' "$UPSTREAM_DECISIONS_FILE" '| lucide | 1.99.0 | visual-ok |'

# 10. 视觉风险分支在 visual-ok 前被 hold
TREE="$(git -C "$REPO" rev-parse 'origin/main^{tree}')"
COMMIT="$(printf 'visual selftest\n' | git -C "$REPO" commit-tree "$TREE" -p origin/main)"
BRANCH='upstream-watch/visual-selftest-20990101-000000'
FAKE_REF="refs/remotes/origin/$BRANCH"
git -C "$REPO" update-ref "$FAKE_REF" "$COMMIT"
printf '{"batch":"frontend","branch":"%s","targets":["lucide"],"versions":{"lucide":"1.98.0"},"status":"ok","commit":"%s"}\n' \
  "$BRANCH" "$COMMIT" > "$REPORTS_TMP/apply-visual-selftest.json"
PENDING_OUT="$(bash "$DIR/pending.sh" 2>/dev/null)"
if printf '%s' "$PENDING_OUT" | grep -q '需要视觉确认'; then pass; else bad 'pending missing visual hold'; fi
expect_ok 'decide V release' bash "$DIR/decide.sh" lucide 1.98.0 V "已检查"
PENDING_OUT="$(bash "$DIR/pending.sh" 2>/dev/null)"
if printf '%s' "$PENDING_OUT" | grep -q '需要视觉确认'; then bad 'visual hold not released'; else pass; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0 ? 1 : 0))
