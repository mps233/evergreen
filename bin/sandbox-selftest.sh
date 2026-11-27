#!/opt/homebrew/bin/bash
# Profile and wrapper regression tests for the P0 sandbox.
# Read-only to the repo; scratch files live under /private/tmp and are removed.

set -uo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WATCH=$(CDPATH= cd -- "$DIR/.." && pwd)
ROOT="/Users/miaopasi/La-pluma"
WT="$WATCH/worktrees"
CACHE="$WATCH/cache"
SANDBOX=/usr/bin/sandbox-exec
TMPBASE="$(mktemp -d /private/tmp/uwcheck.XXXXXX)"
PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }

cleanup() {
  rm -rf "$TMPBASE"
  rm -f "$ROOT/.sandbox-probe" "$ROOT/.sandbox-grandchild" "$WATCH/reports/.sandbox-probe" "$CACHE/.sandbox-allowed" /tmp/claude-sbx-selftest-cwd
}
trap cleanup EXIT

mkdir -p "$WT" "$CACHE/go-build" "$CACHE/go-mod" "$CACHE/go-path" "$CACHE/npm"

if [[ ! -x "$SANDBOX" ]]; then
  echo 'sandbox-exec unavailable'; exit 1
fi

for p in local net git-local git-net; do
  if TMPDIR="$TMPBASE" "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-$p.sb" /usr/bin/true 2>/dev/null; then
    pass
  else
    bad "profile compile: $p"
  fi
done

OUT="$(TMPDIR="$TMPBASE" WT="$WT" CACHE="$CACHE" "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-local.sb" /opt/homebrew/bin/node "$DIR/sandbox-child-test.js" 2>&1)"
for line in 'repo_write DENIED' 'reports_write DENIED' 'data_read DENIED' 'ssh_read DENIED' 'grandchild_write DENIED' 'git_exec DENIED' 'curl_exec DENIED' 'allowed_write OK'; do
  if printf '%s\n' "$OUT" | grep -qF "$line"; then pass; else bad "child test missing: $line"; fi
done

NET_OUT="$(TMPDIR="$TMPBASE" "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-net.sb" /opt/homebrew/bin/node -e "fetch('https://registry.npmjs.org/').then(r=>{console.log('NET:'+r.status);process.exit(r.status===200?0:1)}).catch(e=>{console.error(e.message);process.exit(1)})" 2>&1)"
if printf '%s' "$NET_OUT" | grep -q 'NET:200'; then pass; else bad "net profile fetch: $NET_OUT"; fi

if TMPDIR="$TMPBASE" GIT_TERMINAL_PROMPT=0 "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-git-net.sb" /usr/bin/git ls-remote https://github.com/mps233/La-pluma.git HEAD >/dev/null 2>&1; then
  pass
else
  bad 'git-net ls-remote'
fi

if TMPDIR="$TMPBASE" "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-git-local.sb" /usr/bin/git -C "$ROOT" status --porcelain >/dev/null 2>&1; then
  pass
else
  bad 'git-local status'
fi

GO_BIN="$(command -v go || true)"
if [[ -n "$GO_BIN" ]] && TMPDIR="$TMPBASE" "$SANDBOX" -D WT="$WT" -D CACHE="$CACHE" -f "$DIR/upstream-watch-local.sb" "$GO_BIN" version >/dev/null 2>&1; then
  pass
else
  bad 'local go version'
fi

if "$DIR/sandbox-prefix.sh" /bin/date >/dev/null 2>&1; then pass; else bad 'sandbox-prefix date'; fi
if "$DIR/sandbox-prefix.sh" "git -C $ROOT status --porcelain" >/dev/null 2>&1; then pass; else bad 'sandbox-prefix git status'; fi
if "$DIR/sandbox-prefix.sh" "rtk git -C $ROOT status --porcelain" >/dev/null 2>&1; then pass; else bad 'sandbox-prefix rtk git status'; fi
if "$DIR/sandbox-prefix.sh" "rtk bypass git -C $ROOT status --porcelain" >/dev/null 2>&1; then pass; else bad 'sandbox-prefix rtk bypass git status'; fi
WRAP_WRAPPER="source /Users/miaopasi/.claude/shell-snapshots/snapshot-zzz.sh 2>/dev/null || true && eval 'rtk git -C $ROOT status --porcelain' < /dev/null && pwd -P >| /tmp/claude-sbx-selftest-cwd"
if "$DIR/sandbox-prefix.sh" "$WRAP_WRAPPER" >/dev/null 2>&1; then pass; else bad 'sandbox-prefix shell wrapper git'; fi
GO_CACHE_OUT="$("$DIR/sandbox-prefix.sh" "source /Users/miaopasi/.claude/shell-snapshots/snapshot-zzz.sh 2>/dev/null || true && eval 'rtk go env GOCACHE' < /dev/null && pwd -P >| /tmp/claude-sbx-selftest-cwd" 2>/dev/null)"
if printf '%s' "$GO_CACHE_OUT" | grep -qF "$CACHE/go-build"; then pass; else bad 'sandbox-prefix GOCACHE env'; fi
NPM_CACHE_OUT="$("$DIR/sandbox-prefix.sh" "source /Users/miaopasi/.claude/shell-snapshots/snapshot-zzz.sh 2>/dev/null || true && eval 'rtk npm config get cache' < /dev/null && pwd -P >| /tmp/claude-sbx-selftest-cwd" 2>/dev/null)"
if printf '%s' "$NPM_CACHE_OUT" | grep -qF "$CACHE/npm"; then pass; else bad 'sandbox-prefix npm cache env'; fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0 ? 1 : 0))
