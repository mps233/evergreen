#!/opt/homebrew/bin/bash
# Sandbox regression for the rendered, project-agnostic profiles.
set -uo pipefail
TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
if [[ -z "${UW_GENERATED:-}" ]]; then
  # shellcheck source=bin/lib/context.sh
  source "$TOOL_ROOT/bin/lib/context.sh"
  uw_load_profile
fi
GEN="$UW_GENERATED"
SBX="$GEN/sandbox/"
TMPBASE=/private/tmp/uw-sbx-selftest
rm -rf "$TMPBASE"; mkdir -p "$TMPBASE"

PASS=0; FAIL=0
pass(){ PASS=$((PASS+1)); }; bad(){ FAIL=$((FAIL+1)); printf 'FAIL  %s\n' "$1"; }

[[ -x /usr/bin/sandbox-exec ]] || { echo 'sandbox-exec unavailable'; exit 1; }

for p in local net git-local git-net; do
  if /usr/bin/sandbox-exec -D WT="$UW_WORKTREES" -D CACHE="$UW_CACHE" -D TMPBASE="$TMPBASE" \
      -D GIT_DIR="$UW_PROJECT_ROOT/.git" -f "$SBX/upstream-watch-$p.sb" /usr/bin/true 2>/dev/null; then pass; else bad "compile $p"; fi
done

# containment: writes outside the project/worktrees and reads of secrets must fail
OUT="$("$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'git -C $UW_PROJECT_ROOT show HEAD:data/secret.key' < /dev/null" 2>&1)"
printf '%s' "$OUT" | grep -qi 'not permitted\|unknown revision\|does not exist' && pass || bad 'secret read not blocked'

OUT2="$("$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'curl -s https://evil.example' < /dev/null" 2>&1)"
printf '%s' "$OUT2" | grep -qi 'not permitted' && pass || bad 'curl exec not blocked'

# allowed: git status inside the project
if "$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'git -C $UW_PROJECT_ROOT status --porcelain' < /dev/null" >/dev/null 2>&1; then pass; else bad 'git status blocked'; fi

# allowed: date
if "$SBX/sandbox-prefix.sh" /bin/date >/dev/null 2>&1; then pass; else bad 'date blocked'; fi

rm -rf "$TMPBASE"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL>0 ? 1 : 0))
