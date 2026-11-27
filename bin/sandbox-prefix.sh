#!/bin/sh
# CLAUDE_CODE_SHELL_PREFIX target for the apply agent.
# Classifies the command and runs it under the matching Seatbelt profile.
# Fails closed if sandbox-exec or the profile is missing.

set -u
set -f

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
WATCH=$(CDPATH= cd -- "$DIR/.." && pwd)
SANDBOX_EXEC=/usr/bin/sandbox-exec
BASE=/private/tmp/la-pluma-sandbox

[ -x "$SANDBOX_EXEC" ] || { echo 'LA_PLUMA_SANDBOX_UNAVAILABLE' >&2; exit 126; }

raw=${1:-}
if [ -z "$raw" ]; then
  echo 'sandbox-prefix: empty command' >&2
  exit 126
fi

PREFIX_LOG="$WATCH/logs/sandbox-prefix-$(date +%F).log"
if [ "${LA_PLUMA_SANDBOX_DEBUG:-0}" = "1" ]; then
  {
    printf '=== %s argc=%s\n' "$(date +%H:%M:%S)" "$#"
    for _a in "$@"; do printf 'ARG:%s\n' "$_a"; done
  } >> "$PREFIX_LOG" 2>/dev/null || true
fi

# Claude Code invokes the shell prefix with the whole shell wrapper:
#   source <snapshot> ... && eval '<command>' < /dev/null && pwd -P >| /tmp/...
# Extract the eval payload for COMMAND CLASSIFICATION ONLY; execute the whole
# wrapper so the shell snapshot / pwd bookkeeping still works.
classify=$raw
case "$classify" in
  *"eval '"*) classify=${classify#*eval \'}; classify=${classify%%\'*} ;;
esac

# RTK may wrap the payload as `rtk <cmd>` / `rtk bypass <cmd>`; strip it only
# for classification. The original wrapper is still what gets executed.
case "$classify" in
  'rtk bypass -- '*) classify=${classify#rtk bypass -- } ;;
  'rtk bypass '*) classify=${classify#rtk bypass } ;;
  'rtk -- '*) classify=${classify#rtk -- } ;;
  'rtk run '*) classify=${classify#rtk run } ;;
  'rtk '*) classify=${classify#rtk } ;;
esac
case "$classify" in
  NODE_OPTIONS=--no-experimental-webstorage\ *) classify=${classify#NODE_OPTIONS=--no-experimental-webstorage } ;;
esac

# Execute the actual command without the RTK wrapper inside the eval payload.
exec_raw=$raw
case "$exec_raw" in
  *"eval 'rtk bypass -- "*) exec_raw=$(printf '%s' "$exec_raw" | sed "s/eval 'rtk bypass -- /eval '/") ;;
  *"eval 'rtk bypass "*) exec_raw=$(printf '%s' "$exec_raw" | sed "s/eval 'rtk bypass /eval '/") ;;
  *"eval 'rtk run "*) exec_raw=$(printf '%s' "$exec_raw" | sed "s/eval 'rtk run /eval '/") ;;
  *"eval 'rtk -- "*) exec_raw=$(printf '%s' "$exec_raw" | sed "s/eval 'rtk -- /eval '/") ;;
  *"eval 'rtk "*) exec_raw=$(printf '%s' "$exec_raw" | sed "s/eval 'rtk /eval '/") ;;
esac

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

set -- $classify
profile=local
case "${1:-}" in
  npm)
    shift
    sub=
    while [ $# -gt 0 ]; do
      case "$1" in
        --prefix|--cache|--registry) shift 2 ;;
        --prefix=*|--cache=*|--registry=*) shift ;;
        --ignore-scripts|--no-audit|--no-fund|--legacy-peer-deps|--save-exact|--no-save|-D|--save-dev|--save-prod|--save-optional|--save-peer) shift ;;
        --) shift; sub=${1:-}; break ;;
        -*) shift ;;
        *) sub=$1; break ;;
      esac
    done
    case "$sub" in ci|install|update) profile=net ;; esac
    ;;
  go)
    shift
    if [ "${1:-}" = "-C" ]; then shift 2; fi
    case "${1:-}" in get|mod|list) profile=net ;; esac
    ;;
  git)
    shift
    if [ "${1:-}" = "-C" ]; then shift 2; fi
    case "${1:-}" in push|ls-remote) profile=git-net ;; *) profile=git-local ;; esac
    ;;
esac

PROFILE="$DIR/upstream-watch-$profile.sb"
[ -r "$PROFILE" ] || { echo "LA_PLUMA_SANDBOX_PROFILE_MISSING: $PROFILE" >&2; exit 126; }

"$SANDBOX_EXEC" -D WT="$WATCH/worktrees" -D CACHE="$WATCH/cache" -f "$PROFILE" /bin/zsh -c "$exec_raw"
exit $?
