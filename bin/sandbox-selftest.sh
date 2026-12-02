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
REMOTE="$(uw_git_remote)"; BASE="$(uw_git_base)"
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

# Upstream reads are allowed now: curl must reach the network (DNS failure is
# fine here, exec denial is not).
OUT2="$("$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'curl -sS -m 5 -o /dev/null https://example.invalid' < /dev/null" 2>&1)"
printf '%s' "$OUT2" | grep -qi 'not permitted' && bad 'curl is still blocked in the sandbox' || pass

# The real red lines must still hold: no writes outside the worktree.
OUT3="$("$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'touch /tmp/uw-should-not-exist-probe' < /dev/null" 2>&1)"
[[ -e /tmp/uw-should-not-exist-probe ]] && { bad 'sandbox allowed a write outside the worktree'; rm -f /tmp/uw-should-not-exist-probe; } || pass

# allowed: git status inside the project
if "$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'git -C $UW_PROJECT_ROOT status --porcelain' < /dev/null" >/dev/null 2>&1; then pass; else bad 'git status blocked'; fi

# allowed: date
if "$SBX/sandbox-prefix.sh" /bin/date >/dev/null 2>&1; then pass; else bad 'date blocked'; fi
# git-net: push credential must be readable, other secrets still denied
GH_HOSTS="$HOME/.config/gh/hosts.yml"
if [[ -r "$GH_HOSTS" ]]; then
  _sbx_cat() { /usr/bin/sandbox-exec -D WT="$UW_WORKTREES" -D CACHE="$UW_CACHE" -D TMPBASE="$TMPBASE" \
      -D GIT_DIR="$UW_PROJECT_ROOT/.git" -f "$SBX/upstream-watch-git-net.sb" /bin/cat "$1"; }
  _sbx_cat "$GH_HOSTS" >/dev/null 2>&1 && pass || bad 'gh hosts.yml unreadable in git-net'
  # gh's credential helper needs config.yml + hosts.yml; other gh files stay denied.
  _sbx_cat "$HOME/.config/gh/config.yml" >/dev/null 2>&1 && pass || bad 'gh config.yml unreadable in git-net'
  [[ -f "$HOME/.config/gh/state.yml" ]] && { _sbx_cat "$HOME/.config/gh/state.yml" >/dev/null 2>&1 && bad 'gh state.yml readable' || pass; }
  _sbx_cat "$HOME/.ssh/id_ed25519" >/dev/null 2>&1 && bad 'ssh key readable' || pass
fi
# git-net: an authenticated remote query must work inside the sandbox
if "$SBX/sandbox-prefix.sh" "source /dev/null 2>/dev/null || true && eval 'git -C $UW_PROJECT_ROOT ls-remote $REMOTE $BASE' < /dev/null" >/dev/null 2>&1; then
  pass
else
  bad 'git ls-remote blocked in git-net'
fi

rm -rf "$TMPBASE"
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL>0 ? 1 : 0))
