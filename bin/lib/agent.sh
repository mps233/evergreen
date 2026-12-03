#!/opt/homebrew/bin/bash
# Shared helpers for running work inside a module's Claude session.
#
# The model the operator sees in Alma: one session per module ("Upstream Watch",
# "Upstream Apply", "Arknights Activity", "Tech Research"). Rounds do not open
# terminals of their own — the prompt is typed into that session and the turn
# runs there, so everything a module does is readable in one place and nothing
# accumulates.
#
# Alma lists a terminal only when it carries `alma.session = claude:id:<uuid>`,
# so the module session is a real Claude terminal with a stable session id kept
# in the runtime state.
#
# Sourced after bin/lib/common.sh.

# Absolute paths: `run` does not search the login PATH for its program.
# herdr-core spawns terminals with the core server's environment, not the
# caller's, so PATH must be handed over explicitly: without it the session's
# shell sees only the system dirs and go/npm fail with 127.
UW_SESSION_PATH="${UW_SESSION_PATH:-$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin}"
UW_CLAUDE_BIN="${UW_CLAUDE_BIN:-$HOME/.local/bin/claude}"
UW_HERDR_CORE="${UW_HERDR_CORE:-$HOME/.local/bin/herdr-core}"

uw_agent_available() {
  [[ -x "$UW_HERDR_CORE" ]] || return 1
  "$UW_HERDR_CORE" server status >/dev/null 2>&1
}

# uw_claude_session_args <uuid> -- the flag that starts Claude on that session.
# `--session-id` refuses an id that already exists, and `run --bg` reports only
# that the terminal started, not whether the program then died. So decide from
# Claude's own session files: existing history resumes, a new id is created.
uw_claude_session_args() {
  local uuid="$1"
  if compgen -G "$HOME/.claude/projects/*/$uuid.jsonl" >/dev/null 2>&1; then
    printf '%s\n' "--resume" "$uuid"
  else
    printf '%s\n' "--session-id" "$uuid"
  fi
}

# The space label Alma groups sessions under. It must come from a terminal in
# THIS project: taking the first one on the machine puts the session in whatever
# workspace happened to be listed first (another project, usually).
uw_agent_space() {
  local want="$1" a rec space cwd fallback=""
  [[ -n "$want" ]] || return 0
  want="${want%/}"
  while IFS= read -r a; do
    [[ -n "$a" ]] || continue
    rec="$("$UW_HERDR_CORE" get "$a" 2>/dev/null || true)"
    space="$(printf '%s' "$rec" | jq -r '.labels["herdr.space"] // empty' 2>/dev/null || true)"
    [[ -n "$space" ]] || continue
    cwd="$(printf '%s' "$rec" | jq -r '.cwd // empty' 2>/dev/null || true)"
    cwd="${cwd%/}"
    if [[ "$cwd" == "$want" || "$cwd" == "$want"/* ]]; then
      printf '%s\n' "$space"
      return 0
    fi
    [[ -n "$fallback" ]] || fallback="$space"
  done < <("$UW_HERDR_CORE" ls --all 2>/dev/null | jq -r '.terminals[].address' 2>/dev/null)
  # Nothing in this project is open: any space still beats no space at all.
  [[ -n "$fallback" ]] && printf '%s\n' "$fallback"
  return 0
}

# uw_session_ensure <label> <cwd> [claude args...]
# Prints the address of the module's Claude session, creating it on first use.
# The args are the module's own (settings, budget); they apply for the life of
# the session, which is why each module starts its session once.
uw_session_ensure() {
  local label="$1" cwd="$2"
  shift 2
  local slug addr space uuid_file uuid state i pid title

  # Terminal names are [a-z0-9-_] only; the readable label becomes the title.
  slug="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed -e 's/^-//' -e 's/-$//')"
  [[ -n "$slug" ]] || slug="upstream-watch"

  addr="$("$UW_HERDR_CORE" get "$slug" 2>/dev/null | jq -r '.address // empty' 2>/dev/null || true)"
  if [[ -n "$addr" ]]; then
    state="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.state // empty' 2>/dev/null || true)"
    if [[ "$state" == "live" ]]; then
      printf '%s\n' "$addr"
      return 0
    fi
    "$UW_HERDR_CORE" rm "$addr" >/dev/null 2>&1 || true
  fi

  uuid_file="$UW_RUNTIME_ROOT/sessions/$slug.uuid"
  mkdir -p "$(dirname "$uuid_file")"
  if [[ -s "$uuid_file" ]]; then
    uuid="$(cat "$uuid_file")"
  else
    uuid="$(uuidgen | tr '[:upper:]' '[:lower:]')"
    printf '%s\n' "$uuid" > "$uuid_file"
    chmod 600 "$uuid_file"
  fi

  space="$(uw_agent_space "$cwd")"
  local label_args=()
  [[ -n "$space" ]] && label_args+=("--label" "herdr.space=$space")

  local sess_args
  mapfile -t sess_args < <(uw_claude_session_args "$uuid")
  # The launcher's own session id must not leak in, or the module joins it.
  "$UW_HERDR_CORE" run --json --bg --keep --outlive-parent --name "$slug" --cwd "$cwd" \
    "${label_args[@]}" --no-notify -- /usr/bin/env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_CHILD_NOTES_DIR \
    PATH="$UW_SESSION_PATH" "UPSTREAM_WATCH_PROJECT=${UW_SLUG:-}" HERDR_ENV=0 \
    "$UW_CLAUDE_BIN" "${sess_args[@]}" "$@" >/dev/null 2>&1 || return 1

  addr="$("$UW_HERDR_CORE" get "$slug" 2>/dev/null | jq -r '.address // empty')"
  [[ -n "$addr" ]] || return 1

  # Wait for the TUI: text sent before it is ready is dropped.
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    state="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.status.state // empty' 2>/dev/null || true)"
    [[ "$state" == "idle" || "$state" == "done" ]] && break
    sleep 2
  done

  # Name it, so the session list reads like the module.
  for i in 1 2 3; do
    "$UW_HERDR_CORE" send "$addr" "/rename $label" >/dev/null 2>&1 || true
    sleep 2
    title="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.title // empty' 2>/dev/null || true)"
    [[ "$title" == "$label" ]] && break
  done

  # Label it ourselves as well: Alma's scan can lag, and this is its format.
  for i in 1 2 3 4 5; do
    pid="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.foreground.pid // empty' 2>/dev/null || true)"
    [[ -n "$pid" ]] && break
    sleep 1
  done
  if [[ -n "$pid" ]]; then
    "$UW_HERDR_CORE" label "$addr" "alma.session=claude:id:$uuid" "alma.session.fg=$pid" \
      >/dev/null 2>&1 || true
  fi
  printf '%s\n' "$addr"
}

# uw_session_prompt <address> <prompt> [timeout seconds]
# Waits for the session to be free, types the prompt, and waits out the turn.
# Never types into a working session: Claude would queue the text behind the
# running turn, and a second apply dispatch would then rebind the guard while
# the first one is still editing.
uw_session_prompt() {
  local addr="$1" prompt="$2" timeout_s="${3:-7200}" waited=0 status
  while (( waited < timeout_s )); do
    status="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.status.state // empty' 2>/dev/null || true)"
    if [[ "$status" != "working" ]]; then
      if "$UW_HERDR_CORE" send "$addr" "$prompt" >/dev/null 2>&1; then
        "$UW_HERDR_CORE" wait "$addr" --timeout "$timeout_s" >/dev/null 2>&1
        return $?
      fi
    fi
    "$UW_HERDR_CORE" wait "$addr" --timeout 120 >/dev/null 2>&1 || true
    waited=$((waited + 120))
  done
  printf 'session %s: still busy or prompt rejected\n' "$addr" >&2
  return 1
}

# uw_session_tail <address> <logfile> -- copy the session's screen into the log.
uw_session_tail() {
  local addr="$1" log="$2"
  {
    printf '\n--- %s (%s) ---\n' "$addr" "$(date +%H:%M:%S)"
    "$UW_HERDR_CORE" read "$addr" 2>&1 | tail -80
  } >> "$log" 2>&1 || true
}
