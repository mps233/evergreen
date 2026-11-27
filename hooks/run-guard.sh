#!/bin/sh
# Fail-closed PreToolUse wrapper.
# A missing guard, a crashed Node process or empty output denies the tool call,
# so the agent can never gain a "no hook decision" path around the policy.

set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

if [ "$#" -lt 1 ]; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"guard wrapper: missing guard name"}}'
  exit 0
fi

if [ ! -f "$DIR/$1" ]; then
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"guard wrapper: guard script missing"}}'
  exit 0
fi

OUT=$(/opt/homebrew/bin/node "$DIR/$1" 2>/dev/null) || OUT=""

case "$OUT" in
  *'"permissionDecision"'*) printf '%s\n' "$OUT" ;;
  *) printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"guard wrapper: guard failed closed"}}' ;;
esac
