#!/opt/homebrew/bin/bash
# Render per-project runtime artifacts from the active profile and the tool's
# templates: sandbox profiles, the shell-prefix/run wrappers, agent settings,
# and launchd plists. Output is deterministic and idempotent.

set -euo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
# shellcheck source=bin/lib/context.sh
source "$TOOL_ROOT/bin/lib/context.sh"
uw_load_profile
uw_ensure_runtime

GEN="$UW_GENERATED"
SBX="$GEN/sandbox"
SETTINGS_DIR="$GEN/settings"
PLIST_DIR="$GEN/launchd"
mkdir -p "$SBX" "$SETTINGS_DIR" "$PLIST_DIR"
chmod 700 "$GEN" "$SBX" "$SETTINGS_DIR" "$PLIST_DIR" 2>/dev/null || true

HOME_DIR="${HOME}"
SENSITIVE_RULES="$(python3 "$TOOL_ROOT/bin/render-sensitive-rules.py" "$UW_PROFILE_JSON" "$UW_PROJECT_ROOT")"

render_sb() {
  local name="$1" src="$TOOL_ROOT/sandbox/$1.sb.tmpl" out="$SBX/upstream-watch-$1.sb"
  [[ -f "$src" ]] || { echo "render: missing template $src" >&2; exit 1; }
  python3 "$TOOL_ROOT/bin/render-template.py" "$src" "$out" 600 \
    "PROJECT=$UW_PROJECT_ROOT" \
    "HOME=$HOME_DIR" \
    "RUNTIME=$UW_RUNTIME_ROOT" \
    "GIT_DIR=$UW_PROJECT_ROOT/.git" \
    "SENSITIVE_RULES=$SENSITIVE_RULES"
  echo "rendered sandbox/$name.sb"
}

for p in local net git-local git-net; do render_sb "$p"; done

render_prefix() {
  local out="$SBX/sandbox-prefix.sh"
  python3 "$TOOL_ROOT/bin/render-template.py" "$TOOL_ROOT/templates/sandbox-prefix.sh.tmpl" "$out" 500 \
    "TOOL_ROOT=$TOOL_ROOT" "RUNTIME=$UW_RUNTIME_ROOT" \
    "TMPBASE=/private/tmp/upstream-watch-$UW_SLUG" "SLUG=$UW_SLUG" \
    "GIT_DIR=$UW_PROJECT_ROOT/.git"
  echo "rendered sandbox/sandbox-prefix.sh"
}

render_run() {
  local out="$SBX/sandbox-run.sh"
  python3 "$TOOL_ROOT/bin/render-template.py" "$TOOL_ROOT/templates/sandbox-run.sh.tmpl" "$out" 500 \
    "TOOL_ROOT=$TOOL_ROOT" "RUNTIME=$UW_RUNTIME_ROOT" \
    "TMPBASE=/private/tmp/upstream-watch-$UW_SLUG" "SLUG=$UW_SLUG" \
    "GIT_DIR=$UW_PROJECT_ROOT/.git"
  echo "rendered sandbox/sandbox-run.sh"
}

render_prefix
render_run

render_settings() {
  local out="$SETTINGS_DIR/apply-settings.json"
  jq -n --arg prefix "$SBX/sandbox-prefix.sh" \
        --arg guard "$TOOL_ROOT/hooks/run-guard.sh" \
        --arg project "$UW_SLUG" \
    '{
      env: { CLAUDE_CODE_SHELL_PREFIX: $prefix, UW_PROJECT: $project, UPSTREAM_WATCH_PROJECT: $project },
      hooks: {
        PreToolUse: [{
          matcher: "*",
          hooks: [{ type: "command", command: ("/bin/sh " + $guard + " apply-guard.cjs"), timeout: 15 }]
        }]
      }
    }' > "$out.tmp"
  mv "$out.tmp" "$out"; chmod 600 "$out"
  echo "rendered settings/apply-settings.json"

  local wout="$SETTINGS_DIR/claude-settings.json"
  jq -n --arg guard "$TOOL_ROOT/hooks/run-guard.sh" --arg project "$UW_SLUG" \
    '{
      env: { UW_PROJECT: $project, UPSTREAM_WATCH_PROJECT: $project },
      hooks: {
        PreToolUse: [{
          matcher: "*",
          hooks: [{ type: "command", command: ("/bin/sh " + $guard + " guard.cjs"), timeout: 15 }]
        }]
      }
    }' > "$wout.tmp"
  mv "$wout.tmp" "$wout"; chmod 600 "$wout"
  echo "rendered settings/claude-settings.json"

  for pair in "activity-guard.cjs:activity-settings.json" "research-guard.cjs:research-settings.json"; do
    local guard="${pair%%:*}" name="${pair##*:}"
    jq -n --arg g "$guard" --arg root "$TOOL_ROOT" --arg project "$UW_SLUG" \
      '{env:{UW_PROJECT:$project,UPSTREAM_WATCH_PROJECT:$project},hooks:{PreToolUse:[{matcher:"*",hooks:[{type:"command",command:("/bin/sh " + $root + "/hooks/run-guard.sh " + $g),timeout:15}]}]}}' \
      > "$SETTINGS_DIR/$name.tmp"
    mv "$SETTINGS_DIR/$name.tmp" "$SETTINGS_DIR/$name"; chmod 600 "$SETTINGS_DIR/$name"
    echo "rendered settings/$name"
  done

  local mout="$SETTINGS_DIR/apply-mcp.json"
  printf '{\n  "mcpServers": {}\n}\n' > "$mout"; chmod 600 "$mout"
  echo "rendered settings/apply-mcp.json"
}

render_settings

render_plists() {
  local job enabled expected
  expected="$PLIST_DIR/labels.txt"
  : > "$expected"
  for job in watch apply activity research status sessions; do
    enabled="$(jq -r --arg j "$job" '.launchd.jobs[$j].enabled // false' "$UW_PROFILE_JSON")"
    [[ "$enabled" == "true" ]] || { echo "skip launchd/$job (disabled)"; continue; }
    local suffix label script
    suffix="$(jq -r --arg j "$job" '.launchd.labelSuffixes[$j] // $j' "$UW_PROFILE_JSON")"
    label="$(jq -r --arg s "$suffix" '.launchd.labelPrefix + "." + $s' "$UW_PROFILE_JSON")"
    [[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "render: invalid launchd label: $label" >&2; exit 1; }
    [[ "$label" == "$(uw_cfg .launchd.labelPrefix)".* ]] || { echo "render: label outside prefix: $label" >&2; exit 1; }
    case "$job" in
      watch)    script="bin/watch.sh" ;;
      apply)    script="bin/apply-on-decision.sh" ;;
      activity) script="bin/activity-watch.sh" ;;
      research) script="bin/research-watch.sh" ;;
      status)   script="bin/status-watch.sh" ;;
      sessions) script="bin/ensure-sessions.sh" ;;
      *)        script="" ;;
    esac
    script="$(jq -r --arg j "$job" --arg d "$script" '.launchd.jobs[$j].script // $d' "$UW_PROFILE_JSON")"
    [[ "$script" =~ ^bin/[A-Za-z0-9._/-]+\.(sh|py)$ && "$script" != *..* ]] \
      || { echo "render: invalid launchd script for $job: $script" >&2; exit 1; }
    local real_script
    real_script="$(realpath "$TOOL_ROOT/$script" 2>/dev/null || true)"
    [[ -n "$real_script" && "$real_script" == "$TOOL_ROOT"/* && -f "$real_script" ]] \
      || { echo "render: script escapes the tool root: $script" >&2; exit 1; }
    local out="$PLIST_DIR/$label.plist"
    UW_LABEL="$label" UW_SCRIPT="$real_script" UW_JOB="$job" \
      python3 "$TOOL_ROOT/bin/render-plist.py" "$UW_PROFILE_JSON" > "$out.tmp"
    mv "$out.tmp" "$out"; chmod 600 "$out"
    plutil -lint "$out" >/dev/null || { echo "render: invalid plist $out" >&2; exit 1; }
    printf '%s\n' "$label" >> "$expected"
    echo "rendered launchd/$label.plist"
  done
  chmod 600 "$expected" 2>/dev/null || true
  # generated/launchd is tool-owned: remove plists for jobs that are no longer
  # enabled (or whose label changed) so `launchd install` cannot resurrect them.
  local f label
  for f in "$PLIST_DIR"/*.plist; do
    [[ -f "$f" ]] || continue
    label="$(/usr/libexec/PlistBuddy -c 'Print :Label' "$f" 2>/dev/null || true)"
    [[ -n "$label" ]] || continue
    if ! grep -qxF "$label" "$expected"; then
      rm -f "$f"
      echo "removed stale launchd/$label.plist"
    fi
  done
}

render_plists

render_facts() {
  local out="$GEN/facts.md"
  {
    echo "# Project facts: $UW_SLUG"
    echo
    echo "- projectRoot: \`$UW_PROJECT_ROOT\`"
    echo "- runtimeRoot: \`$UW_RUNTIME_ROOT\`"
    echo "- remote: \`$(uw_git_remote)\`  baseBranch: \`$(uw_git_base)\`  branchPrefix: \`$(uw_branch_prefix)\`"
    echo "- commitAttribution: \`$(uw_cfg '.git.commitAttribution // ""')\`"
    echo "- protectedPaths: $(uw_cfg '.git.protectedPaths // [] | join(", ")')"
    echo "- sensitivePaths: $(uw_cfg '.policy.sensitivePaths // [] | join(", ")')"
    echo "- searchRoots: $(uw_cfg '.policy.searchRoots | join(", ")')"
    for pm in npm go; do
      local wd; wd="$(uw_cfg ".packageManagers.$pm.workdir // empty")"
      [[ -n "$wd" ]] || continue
      echo "- $pm workdir: \`$wd\`"
      echo "  - installArgs: \`$(uw_cfg ".packageManagers.$pm.installArgs // [] | join(\" \")")\`"
      echo "  - scripts: \`$(uw_cfg ".packageManagers.$pm.scripts // [] | join(\", \")")\`"
    done
    echo
    echo "## verify steps"
    echo
    echo '| name | profile | env | cmd |'
    echo '| --- | --- | --- | --- |'
    local n i
    n="$(uw_cfg '.verify.merge | length')"
    for ((i = 0; i < n; i++)); do
      echo "| $(uw_cfg ".verify.merge[$i].name") | $(uw_cfg ".verify.merge[$i].profile") | $(uw_cfg ".verify.merge[$i].env // {} | to_entries | map(.key + \"=\" + .value) | join(\" \")") | \`$(uw_cfg ".verify.merge[$i].cmd | join(\" \")")\` |"
    done
  } > "$out.tmp"
  mv "$out.tmp" "$out"; chmod 600 "$out"
  echo "rendered facts.md"
}

render_facts

jq -n --arg slug "$UW_SLUG" \
      --arg profile "$UW_PROFILE_JSON" \
      --arg project "$UW_PROJECT_ROOT" \
      --arg runtime "$UW_RUNTIME_ROOT" \
      --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{slug:$slug, profile:$profile, projectRoot:$project, runtimeRoot:$runtime, renderedAt:$at}' \
  > "$GEN/manifest.json"
chmod 600 "$GEN/manifest.json"
echo "rendered manifest.json"
