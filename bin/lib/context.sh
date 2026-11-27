#!/opt/homebrew/bin/bash
# Resolve the active project profile and runtime paths.
# Sourced by every entry point. Does not mutate the repository.
#
# Resolution order:
#   UPSTREAM_WATCH_PROFILE (absolute project.json path)
#   UPSTREAM_WATCH_PROJECT (project directory name)
#   ~/.config/upstream-watch/config.json { defaultProject }
#
# A profile is machine-local, absolute, owned by the current user, and not
# writable by group/other (mode & 022 == 0). Invalid profiles fail closed.

set -u

UW_TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
UW_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}/upstream-watch"

uw_fail() {
  printf 'upstream-watch: %s\n' "$*" >&2
  exit 2
}

uw_profile_path() {
  local profile="${UPSTREAM_WATCH_PROFILE:-}"
  local project="${UPSTREAM_WATCH_PROJECT:-}"
  local default_cfg="$UW_CONFIG_HOME/config.json"

  if [[ -n "$profile" ]]; then
    printf '%s\n' "$profile"
    return 0
  fi
  if [[ -z "$project" && -f "$default_cfg" ]]; then
    project="$(jq -r '.defaultProject // empty' "$default_cfg" 2>/dev/null || true)"
  fi
  [[ -n "$project" ]] || uw_fail 'no project selected; use --project, UPSTREAM_WATCH_PROJECT, or config.json defaultProject'
  printf '%s\n' "$UW_CONFIG_HOME/projects/$project/project.json"
}

uw_validate_profile() {
  local profile="$1" real mode owner
  [[ "$profile" = /* ]] || uw_fail "profile path must be absolute: $profile"
  [[ -f "$profile" ]] || uw_fail "profile not found: $profile"
  real="$(realpath "$profile")"
  owner="$(stat -f %u "$profile")"
  [[ "$owner" == "$(id -u)" ]] || uw_fail "profile must be owned by the current user: $profile"
  mode="$(stat -f %Lp "$profile")"
  (( (8#$mode & 8#022) == 0 )) || uw_fail "profile must not be group/other writable (mode $mode): $profile"
  case "$real" in
    */worktrees/*|*/reports/*|*/cache/*|*/generated/*) uw_fail "profile must not live under runtime worktrees/reports/cache/generated: $real" ;;
  esac
  printf '%s\n' "$real"
}

uw_load_profile() {
  : "${UPSTREAM_WATCH_PROFILE:=}"
  : "${UPSTREAM_WATCH_PROJECT:=}"

  UW_PROFILE_JSON="$(uw_profile_path)"
  UW_PROFILE_JSON="$(uw_validate_profile "$UW_PROFILE_JSON")"
  UW_PROFILE_HOME="$(dirname "$UW_PROFILE_JSON")"
  export UW_PROFILE_JSON UW_PROFILE_HOME

  jq -e . "$UW_PROFILE_JSON" >/dev/null 2>&1 || uw_fail "profile is not valid JSON: $UW_PROFILE_JSON"
  UW_SLUG="$(jq -r '.slug // empty' "$UW_PROFILE_JSON")"
  UW_PROJECT_ROOT="$(jq -r '.projectRoot // empty' "$UW_PROFILE_JSON")"
  UW_RUNTIME_ROOT="$(jq -r '.runtimeRoot // empty' "$UW_PROFILE_JSON")"
  [[ -n "$UW_SLUG" ]] || uw_fail 'profile is missing .slug'
  [[ "$UW_PROJECT_ROOT" = /* && -d "$UW_PROJECT_ROOT" ]] || uw_fail "profile .projectRoot is not an existing absolute directory: $UW_PROJECT_ROOT"
  [[ "$UW_RUNTIME_ROOT" = /* ]] || uw_fail "profile .runtimeRoot must be absolute: $UW_RUNTIME_ROOT"
  UW_PROJECT_ROOT="$(realpath "$UW_PROJECT_ROOT")"

  UW_REPORTS="$UW_RUNTIME_ROOT/reports"
  UW_LOGS="$UW_RUNTIME_ROOT/logs"
  UW_PARTIALS="$UW_RUNTIME_ROOT/partials"
  UW_STATE="$UW_RUNTIME_ROOT/state.json"
  UW_DECISIONS="$UW_RUNTIME_ROOT/decisions.md"
  UW_WORKTREES="$UW_RUNTIME_ROOT/worktrees"
  UW_MERGE_WT="$UW_RUNTIME_ROOT/merge-worktree"
  UW_ROLLBACK_WT="$UW_RUNTIME_ROOT/rollback-worktree"
  UW_CACHE="$UW_RUNTIME_ROOT/cache"
  UW_GENERATED="$UW_RUNTIME_ROOT/generated"
  UW_LOCKS="$UW_RUNTIME_ROOT/locks"

  export UW_SLUG UW_PROJECT_ROOT UW_RUNTIME_ROOT
  export UW_REPORTS UW_LOGS UW_PARTIALS UW_STATE UW_DECISIONS
  export UW_WORKTREES UW_MERGE_WT UW_ROLLBACK_WT UW_CACHE UW_GENERATED UW_LOCKS
  export UW_TARGETS="$UW_RUNTIME_ROOT/targets.json"
}

uw_cfg() {
  jq -r "$1" "$UW_PROFILE_JSON"
}

uw_git_remote() { uw_cfg '.git.remote // "origin"'; }
uw_git_base() { uw_cfg '.git.baseBranch // "main"'; }
uw_base_ref() { printf '%s/%s' "$(uw_git_remote)" "$(uw_git_base)"; }
uw_branch_prefix() { uw_cfg '.git.branchPrefix // "upstream-watch/"'; }

uw_ensure_runtime() {
  mkdir -p "$UW_RUNTIME_ROOT" "$UW_REPORTS" "$UW_LOGS" "$UW_PARTIALS" \
    "$UW_WORKTREES" "$UW_CACHE" "$UW_GENERATED" "$UW_LOCKS"
  chmod 700 "$UW_RUNTIME_ROOT" 2>/dev/null || true
  # Derived read-only config files consumed by the existing helper parsers.
  jq '.targets' "$UW_PROFILE_JSON" > "$UW_RUNTIME_ROOT/targets.json.tmp" \
    && mv "$UW_RUNTIME_ROOT/targets.json.tmp" "$UW_RUNTIME_ROOT/targets.json"
  jq '.groups' "$UW_PROFILE_JSON" > "$UW_RUNTIME_ROOT/groups.json.tmp" \
    && mv "$UW_RUNTIME_ROOT/groups.json.tmp" "$UW_RUNTIME_ROOT/groups.json"
  jq '.policy.visualHold // []' "$UW_PROFILE_JSON" > "$UW_RUNTIME_ROOT/visual-hold.json.tmp" \
    && mv "$UW_RUNTIME_ROOT/visual-hold.json.tmp" "$UW_RUNTIME_ROOT/visual-hold.json"
  chmod 600 "$UW_RUNTIME_ROOT/targets.json" "$UW_RUNTIME_ROOT/groups.json" "$UW_RUNTIME_ROOT/visual-hold.json" 2>/dev/null || true
}

uw_project_git() {
  git -C "$UW_PROJECT_ROOT" "$@"
}
