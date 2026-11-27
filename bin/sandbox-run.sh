#!/bin/sh
# Wrap a merge/rollback validation command in sandbox-exec.
# Usage: sandbox-run.sh <merge|rollback> <local|net> <cmd>...
# Fail closed if sandbox-exec, the profile or the stage worktree is missing.

set -u
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WATCH=$(CDPATH= cd -- "$DIR/.." && pwd)
SANDBOX_EXEC=/usr/bin/sandbox-exec
BASE=/private/tmp/la-pluma-sandbox

stage=${1:-}
profile=${2:-}
shift 2 || exit 2
[ -n "$stage" ] && [ -n "$profile" ] && [ $# -gt 0 ] || { echo 'usage: sandbox-run.sh <merge|rollback> <local|net> <cmd>...' >&2; exit 2; }
case "$stage" in merge|rollback) ;; *) echo 'invalid stage' >&2; exit 2 ;; esac
case "$profile" in local|net) ;; *) echo 'invalid profile' >&2; exit 2 ;; esac

ROOT="$WATCH/$stage-worktree"
[ -x "$SANDBOX_EXEC" ] || { echo 'LA_PLUMA_SANDBOX_UNAVAILABLE' >&2; exit 126; }
[ -d "$ROOT" ] || { echo "LA_PLUMA_SANDBOX_WORKTREE_MISSING: $ROOT" >&2; exit 126; }
PROFILE="$DIR/upstream-watch-$profile.sb"
[ -r "$PROFILE" ] || { echo "LA_PLUMA_SANDBOX_PROFILE_MISSING: $PROFILE" >&2; exit 126; }

mkdir -p "$BASE" "$WATCH/cache/go-build" "$WATCH/cache/go-mod" "$WATCH/cache/go-path" "$WATCH/cache/npm" 2>/dev/null || true
TMPDIR=$(mktemp -d "$BASE/run.XXXXXX") || exit 126
export TMPDIR
export GOCACHE="$WATCH/cache/go-build"
export GOMODCACHE="$WATCH/cache/go-mod"
export GOPATH="$WATCH/cache/go-path"
export npm_config_cache="$WATCH/cache/npm"
export GOTELEMETRY=off
export GOENV=off
export NPM_CONFIG_USERCONFIG=/dev/null
export npm_config_userconfig=/dev/null
if [ -n "${GOFLAGS:-}" ]; then export GOFLAGS="$GOFLAGS -buildvcs=false"; else export GOFLAGS=-buildvcs=false; fi
trap 'rm -rf "$TMPDIR"' EXIT HUP INT TERM

"$SANDBOX_EXEC" -D WT="$ROOT" -D CACHE="$WATCH/cache" -f "$PROFILE" "$@"
exit $?
