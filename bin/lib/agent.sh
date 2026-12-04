#!/opt/homebrew/bin/bash
# Shared helpers for running work inside a module's Rex session.
#
# The model the operator sees in the Rex app: one Rex session per module
# ("Upstream Watch", "Upstream Apply", "Arknights Activity", "Tech Research").
# Rounds type their prompt into that session's terminal and the turn runs
# there, so everything a module does is readable in one place and the session
# list never grows. The Rex server owns the sessions, so quitting an app does
# not take them down.
#
# A terminal block reports what its program is doing (OSC 7501): idle, working,
# done, blocked, error. That is what tells a round when its turn is over.
#
# A handle is "session_id|block_id"; treat it as opaque.
#
# Sourced after bin/lib/common.sh.

# Rex is used through its login-shell environment; these paths must not depend
# on whatever PATH the scheduling daemon happened to have.
UW_SESSION_PATH="${UW_SESSION_PATH:-$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}"
export PATH="$UW_SESSION_PATH${PATH:+:$PATH}"
UW_CLAUDE_BIN="${UW_CLAUDE_BIN:-$HOME/.local/bin/claude}"
# Rex ships inside its app bundle and is on PATH only in a shell the app
# configured; a launchd script must find it by path.
UW_REX="${UW_REX:-}"
if [[ -z "$UW_REX" ]]; then
  UW_REX="$(command -v rex 2>/dev/null || true)"
fi
if [[ -z "$UW_REX" ]]; then
  UW_REX="$HOME/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"
fi
# Resolved on use: the profile is loaded after this file is sourced.
uw_rex_state_file() {
  printf '%s\n' "${UW_REX_STATE:-${UW_RUNTIME_ROOT:-}/rex-sessions.json}"
}

uw_agent_available() {
  command -v "$UW_REX" >/dev/null 2>&1 || return 1
  "$UW_REX" whoami >/dev/null 2>&1
}

# uw_rex_slug <label> -- a key for the state file.
uw_rex_slug() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed -e 's/^-//' -e 's/-$//'
}

# uw_rex_session_get <field> -- the shared session's id or label.
uw_rex_session_get() {
  local file; file="$(uw_rex_state_file)"
  [[ -f "$file" ]] || return 0
  jq -r --arg f "$1" '.session[$f] // empty' "$file" 2>/dev/null || true
}

# uw_rex_session_put <session_id> <label>
uw_rex_session_put() {
  local sid="$1" label="$2" tmp file base='{}'
  file="$(uw_rex_state_file)"
  mkdir -p "$(dirname "$file")"
  tmp="$file.tmp.$$"
  [[ -f "$file" ]] && base="$(cat "$file")"
  printf '%s' "$base" | jq --arg sid "$sid" --arg l "$label" \
    '.session = {session_id: $sid, label: $l} | .modules = (.modules // {})' > "$tmp" 2>/dev/null
  [[ -s "$tmp" ]] && chmod 600 "$tmp" && mv "$tmp" "$file"
}

# uw_rex_module_get <slug> <field>
uw_rex_module_get() {
  local file; file="$(uw_rex_state_file)"
  [[ -f "$file" ]] || return 0
  jq -r --arg s "$1" --arg f "$2" '.modules[$s][$f] // empty' "$file" 2>/dev/null || true
}

# uw_rex_module_put <slug> <window_id> <block_id> <label>
uw_rex_module_put() {
  local slug="$1" wid="$2" bid="$3" label="$4" tmp file base='{}'
  file="$(uw_rex_state_file)"
  mkdir -p "$(dirname "$file")"
  tmp="$file.tmp.$$"
  [[ -f "$file" ]] && base="$(cat "$file")"
  printf '%s' "$base" | jq --arg s "$slug" --arg w "$wid" --arg b "$bid" --arg l "$label" \
    '.modules = (.modules // {}) | .modules[$s] = {window_id: $w, block_id: $b, label: $l}' > "$tmp" 2>/dev/null
  [[ -s "$tmp" ]] && chmod 600 "$tmp" && mv "$tmp" "$file"
}

# uw_rex_block_alive <block_id>
uw_rex_block_alive() {
  local bid="$1"
  [[ -n "$bid" ]] || return 1
  "$UW_REX" block inspect "$bid" --json >/dev/null 2>&1
}

# uw_rex_status <session_id> <block_id> -- idle | working | done | blocked | error
# Prints nothing when the program has not reported a status (yet).
uw_rex_status() {
  local sid="$1" bid="$2" out
  out="$("$UW_REX" api call -s "$sid" block.method \
    "{\"block_id\":\"$bid\",\"method\":\"program_status\"}" 2>/dev/null || true)"
  printf '%s' "$out" | jq -r '
    [.records[]?] | map(select((.id // "") == "")) | .[0] // empty | .state // empty
  ' 2>/dev/null || true
}

# uw_rex_session_alive <session_id>
uw_rex_session_alive() {
  local sid="$1"
  [[ -n "$sid" ]] || return 1
  "$UW_REX" session inspect "$sid" --json >/dev/null 2>&1
}

# The shared session's label; every module is a window inside it.
UW_REX_SESSION_LABEL="${UW_REX_SESSION_LABEL:-La-pluma 上游维护}"

# uw_session_ensure <label> <cwd> [claude args...]
# Prints the handle of the module's block, creating the shared session (and the
# module's window) on first use. The args are the module's own (settings,
# budget) and apply for the life of the session.
uw_session_ensure() {
  local label="$1" cwd="$2"
  shift 2
  local slug sid bid wid out i status alive=0

  slug="$(uw_rex_slug "$label")"
  [[ -n "$slug" ]] || slug="upstream-watch"

  sid="$(uw_rex_session_get session_id)"
  if uw_rex_session_alive "$sid"; then
    alive=1
  else
    sid="$("$UW_REX" ls --json 2>/dev/null \
      | jq -r --arg l "$UW_REX_SESSION_LABEL" '.sessions[] | select(.label==$l) | .session_id' \
      | head -1)"
    if uw_rex_session_alive "$sid"; then
      uw_rex_session_put "$sid" "$UW_REX_SESSION_LABEL"
      alive=1
    fi
  fi

  local title="${UW_SESSION_TITLE:-$label}" wid_now
  bid="$(uw_rex_module_get "$slug" block_id)"
  if (( alive )) && uw_rex_block_alive "$bid"; then
    # Keep the tab's display name in step with the profile.
    if [[ "$title" != "$label" ]]; then
      wid_now="$(uw_rex_module_get "$slug" window_id)"
      [[ -n "$wid_now" ]] && "$UW_REX" window rename "$wid_now" "$title" >/dev/null 2>&1 || true
    fi
    printf '%s|%s\n' "$sid" "$bid"
    return 0
  fi

  local cmd=(/usr/bin/env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_CHILD_NOTES_DIR \
    PATH="$UW_SESSION_PATH" "UPSTREAM_WATCH_PROJECT=${UW_SLUG:-}" HERDR_ENV=0 \
    "$UW_CLAUDE_BIN" "$@")

  if (( alive )); then
    out="$("$UW_REX" window new "$title" -s "$sid" -c "$cwd" --focus=false --json -- "${cmd[@]}")" || {
      printf 'session %s: window create failed: %s\n' "$label" "$out" >&2
      return 1
    }
    wid="$(printf '%s' "$out" | jq -r '.window_id // empty')"
    bid="$(printf '%s' "$out" | jq -r '.block_ids[0] // empty')"
  else
    out="$("$UW_REX" new "$UW_REX_SESSION_LABEL" -c "$cwd" --window "$title" --json -- "${cmd[@]}")" || {
      printf 'session %s: create failed: %s\n' "$label" "$out" >&2
      return 1
    }
    sid="$(printf '%s' "$out" | jq -r '.session_id // empty')"
    wid="$(printf '%s' "$out" | jq -r '.initial_windows[0].window_id // empty')"
    bid="$(printf '%s' "$out" | jq -r '.initial_windows[0].block_ids[0] // empty')"
    [[ -n "$sid" ]] && uw_rex_session_put "$sid" "$UW_REX_SESSION_LABEL"
  fi

  if [[ -z "$sid" || -z "$bid" ]]; then
    printf 'session %s: no ids in %s\n' "$label" "$out" >&2
    return 1
  fi
  uw_rex_module_put "$slug" "$wid" "$bid" "$label"

  # Wait for the TUI to report a status; text sent before that is dropped.
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    status="$(uw_rex_status "$sid" "$bid")"
    [[ -n "$status" ]] && break
    sleep 2
  done
  printf '%s|%s\n' "$sid" "$bid"
}

# uw_session_prompt <handle> <prompt> [timeout seconds]
# Types the prompt into the block, submits it, and waits for the turn to end.
uw_session_prompt() {
  local handle="$1" prompt="$2" timeout_s="${3:-7200}"
  local sid="${handle%%|*}" bid="${handle#*|}"
  local status i waited=0 saw_working=0

  # Never type into a working session.
  for i in $(seq 1 60); do
    status="$(uw_rex_status "$sid" "$bid")"
    [[ "$status" == "working" ]] || break
    sleep 10
  done

  printf '%s' "$prompt" | "$UW_REX" send -b "$bid" >/dev/null 2>&1 || return 1
  "$UW_REX" send-key -b "$bid" enter >/dev/null 2>&1 || return 1

  # Wait for the turn to start (so a stale idle is not read as completion).
  for i in $(seq 1 24); do
    status="$(uw_rex_status "$sid" "$bid")"
    [[ "$status" == "working" ]] && { saw_working=1; break; }
    sleep 5
  done

  # Wait for it to stop working.
  while (( waited < timeout_s )); do
    status="$(uw_rex_status "$sid" "$bid")"
    case "$status" in
      done|idle)
        # A session that never reported working may still be starting up; if it
        # was working before, this is the end of the turn.
        (( saw_working )) && return 0
        sleep 10
        status="$(uw_rex_status "$sid" "$bid")"
        [[ "$status" == "done" || "$status" == "idle" ]] && return 0
        ;;
      blocked|error)
        printf 'session %s: program reported %s\n' "$bid" "$status" >&2
        return 1
        ;;
    esac
    sleep 10
    waited=$((waited + 10))
  done
  printf 'session %s: turn did not finish in %ss\n' "$bid" "$timeout_s" >&2
  return 1
}

# uw_session_tail <handle> <logfile> -- copy the block's screen into the log.
uw_session_tail() {
  local handle="$1" log="$2"
  local sid="${handle%%|*}" bid="${handle#*|}"
  {
    printf '\n--- %s (%s) ---\n' "$bid" "$(date +%H:%M:%S)"
    "$UW_REX" capture -b "$bid" --trim 2>&1 | tail -80
  } >> "$log" 2>&1 || true
}
