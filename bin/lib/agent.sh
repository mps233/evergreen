#!/opt/homebrew/bin/bash
# Shared helpers for running an agent under herdr-core.
#
# The model the operator sees in Alma:
#   one persistent Claude session per module  ("Upstream Watch", "Upstream Apply", …)
#   every round's agents start as its children (--parent), so frontend/backend
#   appear inside that one session, not as sessions of their own;
#   children are kept after their turn so the operator can open them and read
#   what the agent did; each round reuses the same child, so a module ends up
#   with one child per group and the list never grows.
#
# Alma only lists a terminal that carries `alma.session = claude:id:<uuid>`, and
# it sets that label itself when the terminal's foreground is Claude Code. So
# the parent is a real Claude session started with a stable `--session-id`, not
# a shell: a shell would never be listed.
#
# Sourced after bin/lib/common.sh.

# Absolute paths: `run` does not search the login PATH for its program.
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

# uw_agent_parent <label> <cwd> -- print the address of the module's session.
#
# Alma lists a terminal only when it can match it to a Claude session id, and it
# matches through Claude's own session files. So the parent is a real Claude
# terminal with a session id kept in the runtime state: the first round starts
# the session, later rounds find the same terminal and reuse it.
uw_agent_parent() {
  local label="$1" cwd="$2" slug addr space uuid_file uuid state i pid
  # Terminal names are [a-z0-9-_] only; the readable label becomes the title.
  slug="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed -e 's/^-//' -e 's/-$//')"
  [[ -n "$slug" ]] || slug="upstream-watch"

  addr="$("$UW_HERDR_CORE" get "$slug" 2>/dev/null | jq -r '.address // empty' 2>/dev/null || true)"
  if [[ -n "$addr" ]]; then
    printf '%s\n' "$addr"
    return 0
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
  "$UW_HERDR_CORE" run --json --bg --keep --name "$slug" --cwd "$cwd" \
    "${label_args[@]}" --no-notify -- "$UW_CLAUDE_BIN" "${sess_args[@]}" >/dev/null 2>&1 || return 1

  addr="$("$UW_HERDR_CORE" get "$slug" 2>/dev/null | jq -r '.address // empty')"
  [[ -n "$addr" ]] || return 1

  # Wait for the TUI: text sent before it is ready is dropped.
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    state="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.status.state // empty' 2>/dev/null || true)"
    [[ "$state" == "idle" || "$state" == "done" ]] && break
    sleep 2
  done

  # One turn so Claude writes the session file Alma reads. The title comes after
  # it: a /rename sent before the TUI is ready is dropped, and the first message
  # would otherwise become the name.
  "$UW_HERDR_CORE" send "$addr" "Reply OK only." >/dev/null 2>&1 || true
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    state="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.status.state // empty' 2>/dev/null || true)"
    [[ "$state" == "done" || "$state" == "idle" ]] && break
    sleep 2
  done
  local title=""
  for i in 1 2 3; do
    "$UW_HERDR_CORE" send "$addr" "/rename $label" >/dev/null 2>&1 || true
    sleep 2
    title="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.title // empty' 2>/dev/null || true)"
    [[ "$title" == "$label" ]] && break
  done

  # Label it ourselves as well: Alma's scan can lag, and this is its own format.
  pid="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.foreground.pid // empty')"
  if [[ -n "$pid" ]]; then
    "$UW_HERDR_CORE" label "$addr" "alma.session=claude:id:$uuid" "alma.session.fg=$pid" \
      >/dev/null 2>&1 || true
  fi
  printf '%s\n' "$addr"
}

# uw_agent_launch <parent> <name> <cwd> <prompt> [claude args...]
# Starts the agent as a child of <parent> and sends the prompt. The terminal is
# kept after its turn so the operator can open it and read what the agent did;
# the next round reuses the same one instead of adding another, so a module ends
# up with one child per group and never grows.
uw_agent_launch() {
  local parent="$1" name="$2" cwd="$3" prompt="$4"
  shift 4
  local out addr reuse=0

  addr="$("$UW_HERDR_CORE" get "$name" 2>/dev/null | jq -r '.address // empty' 2>/dev/null || true)"
  if [[ -n "$addr" ]]; then
    # A finished terminal cannot take another prompt: clear it and start over.
    local state
    state="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.state // empty' 2>/dev/null || true)"
    if [[ "$state" != "live" ]]; then
      "$UW_HERDR_CORE" rm "$addr" >/dev/null 2>&1 || true
      addr=""
    fi
  fi
  if [[ -n "$addr" ]]; then
    reuse=1
    # A previous round may still be running; let it stop before the next prompt.
    "$UW_HERDR_CORE" wait "$addr" --timeout 60 >/dev/null 2>&1 || true
  else
    # Every child gets its own stable Claude session id: Alma matches terminals
    # to sessions through Claude's files, and reusing one id across rounds keeps
    # this child a single row instead of a new one each time. The launcher's own
    # CLAUDE_CODE_SESSION_ID must not leak in, or the child joins that session.
    local uuid_file uuid
    uuid_file="$UW_RUNTIME_ROOT/sessions/child-$name.uuid"
    mkdir -p "$(dirname "$uuid_file")"
    if [[ -s "$uuid_file" ]]; then
      uuid="$(cat "$uuid_file")"
    else
      uuid="$(uuidgen | tr '[:upper:]' '[:lower:]')"
      printf '%s\n' "$uuid" > "$uuid_file"
      chmod 600 "$uuid_file"
    fi
    local sess_args
    mapfile -t sess_args < <(uw_claude_session_args "$uuid")
    out="$("$UW_HERDR_CORE" run --json --bg --keep --parent "$parent" --name "$name" --cwd "$cwd" \
      --no-notify -- /usr/bin/env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_CODE_CHILD_NOTES_DIR \
      "$UW_CLAUDE_BIN" --permission-mode dontAsk "${sess_args[@]}" "$@" 2>&1)" || {
      printf 'agent %s: launch failed: %s\n' "$name" "$out" >&2
      return 1
    }
    addr="$(printf '%s' "$out" | jq -r '.address // empty')"
    if [[ -z "$addr" ]]; then
      printf 'agent %s: no address in %s\n' "$name" "$out" >&2
      return 1
    fi
  fi

  # The TUI needs a moment before it takes text; `--if idle` covers the rest.
  local attempt
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    if "$UW_HERDR_CORE" send --if idle "$addr" "$prompt" >/dev/null 2>&1; then
      printf '%s\n' "$addr"
      return 0
    fi
    sleep 3
  done
  "$UW_HERDR_CORE" send "$addr" "$prompt" >/dev/null 2>&1 || {
    printf 'agent %s: prompt rejected (reuse=%s)\n' "$name" "$reuse" >&2
    return 1
  }

  # Alma lists a terminal by its labels, not by its parent link, so a child
  # without them is invisible. Carry the module session's labels once the
  # program is really running (the pid is unknown before that).
  local parent_rec session space fg i
  parent_rec="$("$UW_HERDR_CORE" get "$parent" 2>/dev/null || true)"
  session="$(printf '%s' "$parent_rec" | jq -r '.labels["alma.session"] // empty' 2>/dev/null || true)"
  space="$(printf '%s' "$parent_rec" | jq -r '.labels["herdr.space"] // empty' 2>/dev/null || true)"
  if [[ -n "$session" ]]; then
    for i in 1 2 3 4 5 6 7 8 9 10; do
      fg="$("$UW_HERDR_CORE" get "$addr" 2>/dev/null | jq -r '.foreground.pid // empty' 2>/dev/null || true)"
      [[ -n "$fg" ]] && break
      sleep 1
    done
    if [[ -n "$fg" ]]; then
      local carry=("--label" "alma.session=$session" "--label" "alma.session.fg=$fg")
      [[ -n "$space" ]] && carry+=("--label" "herdr.space=$space")
      "$UW_HERDR_CORE" label "$addr" "${carry[@]}" >/dev/null 2>&1 || true
    fi
  fi
  printf '%s\n' "$addr"
}

# uw_agent_wait <address> [seconds] -- 0 when the terminal stopped working.
#
# The terminal is left running: Claude sits at its prompt, and the operator can
# open the session later to read what the agent did. The next round reuses it.
uw_agent_wait() {
  local addr="$1" timeout_s="${2:-7200}"
  "$UW_HERDR_CORE" wait "$addr" --timeout "$timeout_s" >/dev/null 2>&1
}

# uw_agent_tail <address> <logfile> -- copy the terminal's screen into the log.
uw_agent_tail() {
  local addr="$1" log="$2"
  {
    printf '\n--- %s (%s) ---\n' "$addr" "$(date +%H:%M:%S)"
    "$UW_HERDR_CORE" read "$addr" 2>&1 | tail -80
  } >> "$log" 2>&1 || true
}
