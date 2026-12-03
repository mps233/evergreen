#!/opt/homebrew/bin/bash
# Regression tests for the shell pipeline scripts that had no coverage:
#   sync-local-main.sh  fast-forwards the checkout to the profile base ref
#   gc.sh               respects locks/.merge.lock and cleans the npm workdir cache
#   watch.sh            refuses to start when another watch holds the lock
#   merge.sh            backfills decisions for branches already on the base ref
#   render-runtime.sh   removes stale launchd plists and writes labels.txt
#   launchd.sh          prunes loaded labels that are no longer rendered
#   rollback.sh         reaches verification with BEFORE_DIFF defined
#
# Runs entirely in mktemp dirs with synthetic git remotes and profiles.
# Never touches the live runtime, decisions.md or state.json.

set -uo pipefail

TOOL_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
TMP="$(mktemp -d -t uw-script-selftest)"
trap 'rm -rf "$TMP"' EXIT
TODAY="$(date +%F)"

# Do not let a caller's UW_* environment redirect these tests at the live profile.
unset UW_PROFILE_JSON UW_PROJECT_ROOT UW_RUNTIME_ROOT UW_REPORTS UW_STATE \
  UW_DECISIONS UW_LOGS UW_PARTIALS UW_WORKTREES UW_MERGE_WT UW_ROLLBACK_WT \
  UW_CACHE UW_GENERATED UW_LOCKS UW_SLUG UW_TARGETS UW_TOOL_ROOT \
  UPSTREAM_WATCH_PROFILE UPSTREAM_WATCH_PROJECT \
  UPSTREAM_DECISIONS_FILE UPSTREAM_REPORTS_DIR UPSTREAM_PROPOSAL_DIR

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; }
has()  { local label="$1" file="$2" needle="$3"; if grep -qF "$needle" "$file" 2>/dev/null; then pass; else bad "$label"; fi; }

run_capture() {
  local label="$1"; shift
  if "$@" >"$TMP/$label.out" 2>&1; then
    pass
  else
    bad "$label exited nonzero"
  fi
}

make_repo() {
  local root="$1"
  mkdir -p "$root/remote.git" "$root/seed"
  git init --bare --initial-branch=main "$root/remote.git" >/dev/null 2>&1
  git -C "$root/seed" init --initial-branch=main >/dev/null 2>&1
  git -C "$root/seed" config user.name Test
  git -C "$root/seed" config user.email test@example.invalid
  printf 'one\n' > "$root/seed/file.txt"
  git -C "$root/seed" add file.txt >/dev/null 2>&1
  git -C "$root/seed" commit -m one >/dev/null 2>&1
  git -C "$root/seed" remote add origin "$root/remote.git"
  git -C "$root/seed" push origin main >/dev/null 2>&1

  git clone "$root/remote.git" "$root/project" >/dev/null 2>&1
  git -C "$root/project" config user.name Test
  git -C "$root/project" config user.email test@example.invalid

  printf 'two\n' >> "$root/seed/file.txt"
  git -C "$root/seed" add file.txt >/dev/null 2>&1
  git -C "$root/seed" commit -m two >/dev/null 2>&1
  git -C "$root/seed" push origin main >/dev/null 2>&1
}

write_profile() {
  local path="$1" slug="$2" project="$3" runtime="$4"
  jq -n --arg slug "$slug" --arg project "$project" --arg runtime "$runtime" '
    {
      version: 1,
      slug: $slug,
      projectRoot: $project,
      runtimeRoot: $runtime,
      git: {remote: "origin", baseBranch: "main", branchPrefix: "upstream-watch/"},
      herdr: {workspace: "selftest", tabs: {}},
      launchd: {labelPrefix: "com.example.upstream-watch.selftest", jobs: {}},
      packageManagers: {npm: {workdir: "client"}, go: {workdir: "go"}},
      ecosystems: {},
      targets: {},
      groups: {},
      verify: {merge: []},
      policy: {sensitivePaths: [], searchRoots: []},
      modules: {},
      notifications: {channels: ["none"]}
    }' > "$path"
}

# --------------------------------------------------------- sync-local-main

SYNC_ROOT="$TMP/sync"
make_repo "$SYNC_ROOT"
write_profile "$SYNC_ROOT/project.json" selftest-sync "$SYNC_ROOT/project" "$SYNC_ROOT/runtime"
mkdir -p "$SYNC_ROOT/runtime/logs"
git -C "$SYNC_ROOT/project" fetch origin main >/dev/null 2>&1

run_capture sync env UPSTREAM_WATCH_PROFILE="$SYNC_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/sync-local-main.sh"

SYNC_LOCAL="$(git -C "$SYNC_ROOT/project" rev-parse HEAD 2>/dev/null || true)"
SYNC_REMOTE="$(git -C "$SYNC_ROOT/seed" rev-parse HEAD 2>/dev/null || true)"
if [[ -n "$SYNC_LOCAL" && "$SYNC_LOCAL" == "$SYNC_REMOTE" ]]; then
  pass
else
  bad 'sync-local-main did not fast-forward main'
fi
has 'sync-local-main log' "$SYNC_ROOT/runtime/logs/local-sync.log" '已同步'
if grep -q 'unbound variable' "$TMP/sync.out" 2>/dev/null; then
  bad 'sync-local-main hit an unbound variable'
else
  pass
fi

# ------------------------------------------------------------------- gc

GC_ROOT="$TMP/gc"
make_repo "$GC_ROOT"
git -C "$GC_ROOT/project" fetch origin main >/dev/null 2>&1
git -C "$GC_ROOT/project" merge --ff-only origin/main >/dev/null 2>&1
write_profile "$GC_ROOT/project.json" selftest-gc "$GC_ROOT/project" "$GC_ROOT/runtime"
mkdir -p "$GC_ROOT/runtime/logs" "$GC_ROOT/runtime/worktrees" "$GC_ROOT/runtime/partials" \
  "$GC_ROOT/runtime/cache" "$GC_ROOT/runtime/merge-worktree/client/node_modules" \
  "$GC_ROOT/runtime/merge-worktree/.npm-cache" "$GC_ROOT/runtime/locks/.merge.lock"
printf 'x\n' > "$GC_ROOT/runtime/merge-worktree/client/node_modules/x"
printf 'x\n' > "$GC_ROOT/runtime/merge-worktree/.npm-cache/x"

run_capture gc-locked env UPSTREAM_WATCH_PROFILE="$GC_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/gc.sh" --apply --days 0
if [[ -d "$GC_ROOT/runtime/merge-worktree/client/node_modules" ]]; then
  pass
else
  bad 'gc ignored locks/.merge.lock'
fi
has 'gc lock log' "$GC_ROOT/runtime/logs/gc-$TODAY.log" '流水线锁'

rmdir "$GC_ROOT/runtime/locks/.merge.lock"
run_capture gc env UPSTREAM_WATCH_PROFILE="$GC_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/gc.sh" --apply --days 0
if [[ ! -d "$GC_ROOT/runtime/merge-worktree/client/node_modules" ]]; then
  pass
else
  bad 'gc did not remove the npm workdir cache'
fi
if [[ ! -d "$GC_ROOT/runtime/merge-worktree/.npm-cache" ]]; then
  pass
else
  bad 'gc did not remove the worktree npm cache'
fi
if grep -q 'command not found' "$TMP/gc.out" 2>/dev/null; then
  bad 'gc called uw_cfg before sourcing common.sh'
else
  pass
fi

# --------------------------------------------------------------- watch lock

WATCH_ROOT="$TMP/watch"
make_repo "$WATCH_ROOT"
write_profile "$WATCH_ROOT/project.json" selftest-watch "$WATCH_ROOT/project" "$WATCH_ROOT/runtime"
jq '.git.syncLocalMain = false
    | .modules.watch = {enabled: true}
    | .groups = {selftest: ["x"]}
    | .targets = {x: {ecosystem: "npm", package: "x"}}
    | .herdr.workspace = "selftest"' \
  "$WATCH_ROOT/project.json" > "$WATCH_ROOT/project.json.tmp"
mv "$WATCH_ROOT/project.json.tmp" "$WATCH_ROOT/project.json"
mkdir -p "$WATCH_ROOT/runtime/logs"
printf '{"enabled":true}\n' > "$WATCH_ROOT/runtime/state.json"

run_capture watch-dry-run env UPSTREAM_WATCH_PROFILE="$WATCH_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/watch.sh" --dry-run --group selftest
has 'watch dry-run state' "$TMP/watch-dry-run.out" 'state='
has 'watch dry-run decisions' "$TMP/watch-dry-run.out" 'decisions='

mkdir -p "$WATCH_ROOT/runtime/locks/.watch.lock"
run_capture watch-lock env UPSTREAM_WATCH_PROFILE="$WATCH_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/watch.sh" --group selftest
has 'watch lock log' "$TMP/watch-lock.out" '已有巡检在运行'
if [[ -d "$WATCH_ROOT/runtime/locks/.watch.lock" ]]; then
  pass
else
  bad 'watch.sh removed a lock it did not own'
fi
if grep -q '找不到 workspace' "$TMP/watch-lock.out" 2>/dev/null; then
  bad 'watch.sh reached herdr despite an existing lock'
else
  pass
fi

# -------------------------------------- apply reuses an existing agent tab
# A closed tab is gone from `herdr tab list`, but its session stays in the UI.
# Opening a new one every round is what piled them up; an agent from an earlier
# round still knows its tab, so reuse that instead.
TAB_ROOT="$TMP/apply-tab"
make_repo "$TAB_ROOT"
write_profile "$TAB_ROOT/project.json" selftest-tab "$TAB_ROOT/project" "$TAB_ROOT/runtime"
jq '.modules = {apply: {enabled: true}}
    | .targets = {x: {ecosystem: "npm", package: "x"}}
    | .herdr.workspace = "selftest"
    | .herdr.applyAgentPrefix = "uw-test-apply"' \
  "$TAB_ROOT/project.json" > "$TAB_ROOT/project.json.tmp"
mv "$TAB_ROOT/project.json.tmp" "$TAB_ROOT/project.json"
mkdir -p "$TAB_ROOT/runtime/logs" "$TAB_ROOT/runtime/reports" "$TAB_ROOT/runtime/locks"
printf '{"enabled":true,"autoApply":true,"autoMergeToMain":false,"targets":{}}\n' \
  > "$TAB_ROOT/runtime/state.json"
printf -- '- 2026-12-03 | x | 1.0.1 | apply | selftest\n' > "$TAB_ROOT/runtime/decisions.md"

# A `herdr` stub: the tab list has no `Upstream Apply` tab, but the agent from
# the previous round reports one. apply.sh must reuse it, not create another.
FAKE_HERDR="$TAB_ROOT/bin"
mkdir -p "$FAKE_HERDR"
cat > "$FAKE_HERDR/herdr" <<'CMDSTUB'
#!/bin/sh
case "$1 $2" in
  "workspace list") echo '{"result":{"workspaces":[{"label":"selftest","workspace_id":"w9"}]}}' ;;
  "tab list") echo '{"result":{"tabs":[{"tab_id":"w9:t1","label":"Other"}]}}' ;;
  "tab create") echo '{"result":{"tab":{"tab_id":"w9:NEW"}}}' ;;
  "agent get")
    case "$3" in
      uw-test-apply-frontend) echo '{"result":{"agent":{"tab_id":"w9:t5","agent_status":"done"}}}' ;;
      *) exit 1 ;;
    esac ;;
  "pane list") echo '{"result":{"panes":[{"tab_id":"w9:t5","pane_id":"w9:p1"}]}}' ;;
  *) exit 0 ;;
esac
CMDSTUB
chmod +x "$FAKE_HERDR/herdr"

run_capture apply-tab env PATH="$FAKE_HERDR:$PATH" \
  UPSTREAM_WATCH_PROFILE="$TAB_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/apply.sh" --dry-run
if grep -q 'w9:NEW' "$TMP/apply-tab.out" 2>/dev/null; then
  bad 'apply created a new tab although an agent tab was available'
else
  pass
fi

# ------------------------------------------------------- merge backfill

MERGE_ROOT="$TMP/merge"
make_repo "$MERGE_ROOT"
git -C "$MERGE_ROOT/project" fetch origin main >/dev/null 2>&1
git -C "$MERGE_ROOT/project" merge --ff-only origin/main >/dev/null 2>&1
MERGE_BRANCH="upstream-watch/frontend-20260101-000000"
MERGE_SHA="$(git -C "$MERGE_ROOT/project" rev-parse origin/main)"
git -C "$MERGE_ROOT/project" branch "$MERGE_BRANCH" origin/main >/dev/null 2>&1
git -C "$MERGE_ROOT/project" push origin "$MERGE_BRANCH" >/dev/null 2>&1
write_profile "$MERGE_ROOT/project.json" selftest-merge "$MERGE_ROOT/project" "$MERGE_ROOT/runtime"
jq '.git.syncLocalMain = false
    | .modules.merge = {enabled: true}
    | .targets = {x: {ecosystem: "npm", package: "x"}}' \
  "$MERGE_ROOT/project.json" > "$MERGE_ROOT/project.json.tmp"
mv "$MERGE_ROOT/project.json.tmp" "$MERGE_ROOT/project.json"
mkdir -p "$MERGE_ROOT/runtime/logs" "$MERGE_ROOT/runtime/reports" "$MERGE_ROOT/runtime/locks"
printf '{"enabled":true,"autoMergeToMain":false}\n' > "$MERGE_ROOT/runtime/state.json"
printf -- '- 2026-11-28 | x | 1.0.0 | apply | selftest\n' > "$MERGE_ROOT/runtime/decisions.md"
jq -n --arg branch "$MERGE_BRANCH" --arg commit "$MERGE_SHA" \
  '{batch: "frontend", branch: $branch, targets: ["x"], versions: {x: "1.0.0"},
    commit: $commit, status: "ok"}' \
  > "$MERGE_ROOT/runtime/reports/apply-frontend-20260101-000000.json"

run_capture merge-backfill env UPSTREAM_WATCH_PROFILE="$MERGE_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/merge.sh" --no-push
has 'merge backfill log' "$TMP/merge-backfill.out" '已回写'
has 'merge decisions done' "$MERGE_ROOT/runtime/decisions.md" '| done |'
if grep -q '| apply |' "$MERGE_ROOT/runtime/decisions.md"; then
  bad 'merge backfill left an apply line'
else
  pass
fi

# ------------------------------------- merge clean diff (set -e regression)
# A clean protected-path check returns 1; under `set -e` that must not abort
# the merge before verification/push.
CLEAN_ROOT="$TMP/merge-clean"
make_repo "$CLEAN_ROOT"
git -C "$CLEAN_ROOT/project" fetch origin main >/dev/null 2>&1
git -C "$CLEAN_ROOT/project" reset --hard origin/main >/dev/null 2>&1
CLEAN_BRANCH="upstream-watch/frontend-20260102-000000"
git -C "$CLEAN_ROOT/project" checkout -b "$CLEAN_BRANCH" origin/main >/dev/null 2>&1
printf 'changed\n' >> "$CLEAN_ROOT/project/file.txt"
git -C "$CLEAN_ROOT/project" add file.txt >/dev/null 2>&1
git -C "$CLEAN_ROOT/project" commit -m bump >/dev/null 2>&1
CLEAN_SHA="$(git -C "$CLEAN_ROOT/project" rev-parse HEAD)"
git -C "$CLEAN_ROOT/project" push origin "$CLEAN_BRANCH" >/dev/null 2>&1
git -C "$CLEAN_ROOT/project" checkout main >/dev/null 2>&1

write_profile "$CLEAN_ROOT/project.json" selftest-clean "$CLEAN_ROOT/project" "$CLEAN_ROOT/runtime"
jq '.git.syncLocalMain = false
    | .modules.merge = {enabled: true}
    | .targets = {x: {ecosystem: "npm", package: "x"}}
    | .verify = {merge: [], docker: {enabled: false}}'   "$CLEAN_ROOT/project.json" > "$CLEAN_ROOT/project.json.tmp"
mv "$CLEAN_ROOT/project.json.tmp" "$CLEAN_ROOT/project.json"
mkdir -p "$CLEAN_ROOT/runtime/logs" "$CLEAN_ROOT/runtime/reports" "$CLEAN_ROOT/runtime/locks" \
         "$CLEAN_ROOT/runtime/generated/sandbox"
printf '{"enabled":true,"autoMergeToMain":false}\n' > "$CLEAN_ROOT/runtime/state.json"
printf -- '- 2026-12-02 | x | 1.0.1 | apply | selftest\n' > "$CLEAN_ROOT/runtime/decisions.md"
jq -n --arg branch "$CLEAN_BRANCH" --arg commit "$CLEAN_SHA" \
  '{batch: "frontend", branch: $branch, targets: ["x"], versions: {x: "1.0.1"},
    commit: $commit, status: "ok"}' \
  > "$CLEAN_ROOT/runtime/reports/apply-frontend-20260102-000000.json"
# Stub the sandbox wrapper so verification is instant and deterministic.
printf '#!/bin/sh\nexit 0\n' > "$CLEAN_ROOT/runtime/generated/sandbox/sandbox-run.sh"
chmod +x "$CLEAN_ROOT/runtime/generated/sandbox/sandbox-run.sh"
for p in local net; do : > "$CLEAN_ROOT/runtime/generated/sandbox/upstream-watch-$p.sb"; done

run_capture merge-clean env UPSTREAM_WATCH_PROFILE="$CLEAN_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/merge.sh" --no-push
has 'merge clean diff reaches verification' "$TMP/merge-clean.out" '开始验证合并结果'
has 'merge clean diff completes' "$TMP/merge-clean.out" 'no-push'
if grep -q '受保护路径检查失败' "$TMP/merge-clean.out"; then
  bad 'clean diff was misreported as a protected-path error'
else
  pass
fi

# ------------------------------------------------ daily failure exit code
DAY_ROOT="$TMP/daily-fail"
mkdir -p "$DAY_ROOT/project" "$DAY_ROOT/runtime/logs" "$DAY_ROOT/runtime/reports" \
         "$DAY_ROOT/runtime/locks" "$DAY_ROOT/runtime/partials" "$DAY_ROOT/runtime/worktrees" \
         "$DAY_ROOT/runtime/cache" "$DAY_ROOT/runtime/generated" "$DAY_ROOT/runtime/merge-worktree"
write_profile "$DAY_ROOT/project.json" selftest-daily "$DAY_ROOT/project" "$DAY_ROOT/runtime"
jq '.modules = {watch: {enabled: true}, web: {enabled: false}}' \
  "$DAY_ROOT/project.json" > "$DAY_ROOT/project.json.tmp"
mv "$DAY_ROOT/project.json.tmp" "$DAY_ROOT/project.json"
printf '{"enabled":tr' > "$DAY_ROOT/runtime/state.json"   # corrupt on purpose
: > "$DAY_ROOT/runtime/decisions.md"
if env UPSTREAM_WATCH_PROFILE="$DAY_ROOT/project.json" bash "$TOOL_ROOT/bin/daily.sh" \
    >"$TMP/daily-fail.out" 2>&1; then
  bad 'daily.sh exited 0 despite a failed step'
else
  pass
fi
has 'daily reports the failed steps' "$TMP/daily-fail.out" 'daily done with failures'

# -------------------------------- removed package must not stay "installed"
# lucide was deleted from the project but the watch kept reporting updates
# because state.json still carried the old version.
SY_ROOT="$TMP/sync-removed"
mkdir -p "$SY_ROOT/project/client" "$SY_ROOT/runtime/logs"
printf '{"name":"x","dependencies":{},"devDependencies":{}}\n' > "$SY_ROOT/project/client/package.json"
printf '{"packages":{"":{"name":"x"},"node_modules/react":{"version":"19.3.1"}}}\n' \
  > "$SY_ROOT/project/client/package-lock.json"
write_profile "$SY_ROOT/project.json" selftest-sync "$SY_ROOT/project" "$SY_ROOT/runtime"
jq '.targets = {react: {ecosystem: "npm", package: "react"},
                 lucide: {ecosystem: "npm", package: "lucide-react"}}
    | .installedSources = {npm: {type: "npm-lockfile", path: "client/package-lock.json"}}' \
  "$SY_ROOT/project.json" > "$SY_ROOT/project.json.tmp"
mv "$SY_ROOT/project.json.tmp" "$SY_ROOT/project.json"
printf '{"enabled":true,"targets":{"react":{"installed":"19.3.1"},"lucide":{"installed":"1.82.0"}}}\n' \
  > "$SY_ROOT/runtime/state.json"

if env UPSTREAM_WATCH_PROJECT="" UPSTREAM_WATCH_PROFILE="$SY_ROOT/project.json" \
    python3 "$TOOL_ROOT/bin/sync-installed.py" >"$TMP/sync-removed.out" 2>&1; then
  pass
else
  bad 'sync-installed failed on a removed package'
fi
if jq -e '.targets.lucide.installed == null and .targets.lucide.present == false' \
    "$SY_ROOT/runtime/state.json" >/dev/null 2>&1; then
  pass
else
  bad 'sync-installed kept a stale installed version for a removed package'
fi
has 'sync-installed reports the removal' "$TMP/sync-removed.out" '已从项目移除'

# ------------------------------------ proposals for removed targets ignored
PW_ROOT="$TMP/pending-removed"
mkdir -p "$PW_ROOT/runtime/logs" "$PW_ROOT/runtime/reports"
cp "$SY_ROOT/project.json" "$PW_ROOT/project.json"
printf '{"enabled":true,"autoApply":false,"autoMergeToMain":false,"targets":{}}\n' \
  > "$PW_ROOT/runtime/state.json"
: > "$PW_ROOT/runtime/decisions.md"
printf -- '- lucide | 1.84.0 | review | removed dependency\n' \
  > "$PW_ROOT/runtime/reports/decisions-proposed-2026-12-02-frontend-ui.md"
run_capture pending-removed env UPSTREAM_WATCH_PROFILE="$PW_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/pending.sh"
if grep -q 'lucide' "$TMP/pending-removed.out"; then
  bad 'pending still lists a target that left the watchlist'
else
  pass
fi

# ------------------------------------------- chat reply becomes a decision
RP_ROOT="$TMP/replies"
mkdir -p "$RP_ROOT/project" "$RP_ROOT/runtime/logs" "$RP_ROOT/runtime/reports/archive"
write_profile "$RP_ROOT/project.json" selftest-reply "$RP_ROOT/project" "$RP_ROOT/runtime"
jq '.targets = {vite: {ecosystem: "npm", package: "vite"},
                 MaaCore: {ecosystem: "external"}}
    | .policy.denyAutoApply = ["MaaCore"]' \
  "$RP_ROOT/project.json" > "$RP_ROOT/project.json.tmp"
mv "$RP_ROOT/project.json.tmp" "$RP_ROOT/project.json"
printf '{"enabled":true,"targets":{}}\n' > "$RP_ROOT/runtime/state.json"
: > "$RP_ROOT/runtime/decisions.md"
printf -- '- vite | 8.4.1 | review | up\n' \
  > "$RP_ROOT/runtime/reports/decisions-proposed-2026-12-02-frontend-ui.md"
printf -- '- vite | 8.4.1 | Y | ok\n- letmein | 1.0.0 | Y | unknown target\n- vite | 9.9.9 | Y | not proposed\n- MaaCore | 6.23.3 | Y | pinned\n' \
  > "$RP_ROOT/runtime/reports/decisions-reply-2026-12-02-frontend-ui.md"

run_capture replies env UPSTREAM_WATCH_PROFILE="$RP_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/consume-replies.sh"
has 'reply became an apply decision' "$RP_ROOT/runtime/decisions.md" '| vite | 8.4.1 | apply |'
if grep -q 'letmein' "$RP_ROOT/runtime/decisions.md"; then
  bad 'reply accepted an unknown target'
else
  pass
fi
if grep -q '9.9.9' "$RP_ROOT/runtime/decisions.md"; then
  bad 'reply accepted an unproposed version'
else
  pass
fi
if grep -qE '\| MaaCore \| 6.23.3 \| apply' "$RP_ROOT/runtime/decisions.md"; then
  bad 'reply auto-applied a pinned target'
else
  pass
fi
# the reply file must be archived so it cannot be replayed
if ls "$RP_ROOT/runtime/reports/archive/"decisions-reply-* >/dev/null 2>&1; then
  pass
else
  bad 'consumed reply file was not archived'
fi
run_capture replies-again env UPSTREAM_WATCH_PROFILE="$RP_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/consume-replies.sh"
[[ "$(grep -c '| vite | 8.4.1 |' "$RP_ROOT/runtime/decisions.md")" == "1" ]] \
  && pass || bad 'reply was applied twice'

# ------------------------------------- apply can read upstream sources
# The apply agent previously could not clone/fetch/curl, so upgrading a
# vendored dependency was impossible.
UP_ROOT="$TMP/upstream-reads"
make_repo "$UP_ROOT"
mkdir -p "$UP_ROOT/runtime/worktrees" "$UP_ROOT/runtime/logs"
write_profile "$UP_ROOT/project.json" selftest-up "$UP_ROOT/project" "$UP_ROOT/runtime"
WT="$UP_ROOT/runtime/worktrees/batch-1"
mkdir -p "$WT"
for spec in \
  "cat client/package.json:allow" \
  "cat /etc/passwd:deny" \
  "curl -sS https://api.github.com/repos/a/b:allow" \
  "curl -o out.txt https://x:deny" \
  "git clone https://github.com/a/b $UP_ROOT/runtime/worktrees/up:allow" \
  "git clone https://github.com/a/b /tmp/elsewhere:deny" \
  "git -C $WT fetch origin:allow" \
  "git -C $WT push origin main:deny" \
  "gh api repos/a/b/tags:allow" \
  "find . -name '*.ts':allow"; do
  cmd="${spec%:*}"
  want="${spec##*:}"
  got="$(env UPSTREAM_WATCH_PROFILE="$UP_ROOT/project.json" \
    CLAUDE_CODE_SHELL_PREFIX="$UP_ROOT/runtime/generated/sandbox/sandbox-prefix.sh" \
    UW_APPLY_WORKTREE="$WT" \
    node "$TOOL_ROOT/hooks/apply-guard.cjs" <<EOF 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision // "ERR"' 2>/dev/null
{"tool_name":"Bash","tool_input":{"command":"$cmd"}}
EOF
)"
  if [[ "$got" == "$want" ]]; then pass; else bad "guard $cmd: want $want got ${got:-none}"; fi
done
# The upload/overwrite flags stay denied.
got="$(env UPSTREAM_WATCH_PROFILE="$UP_ROOT/project.json" \
  CLAUDE_CODE_SHELL_PREFIX="$UP_ROOT/runtime/generated/sandbox/sandbox-prefix.sh" \
  UW_APPLY_WORKTREE="$WT" \
  node "$TOOL_ROOT/hooks/apply-guard.cjs" <<EOF 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision // "ERR"' 2>/dev/null
{"tool_name":"Bash","tool_input":{"command":"curl -F file=@x https://api.github.com"}}
EOF
)"
[[ "$got" == "deny" ]] && pass || bad "curl -F should stay denied (got ${got:-none})"

# ------------------------- one Apply session: the batch comes from active.json
# A single session runs every batch, so the process env cannot name the
# worktree; the launcher writes apply-slots/active.json instead.
SLOTS="$UP_ROOT/runtime/apply-slots"
mkdir -p "$SLOTS"
cat > "$SLOTS/front.json" <<EOF
{"worktree":"$WT","branch":"upstream-watch/front-20261203-120000","batch":"front","stamp":"20261203-120000"}
EOF
printf '{"slot":"front"}\n' > "$SLOTS/active.json"
for spec in \
  "git -C $WT status:allow" \
  "git -C /tmp status:deny"; do
  cmd="${spec%:*}"
  want="${spec##*:}"
  got="$(env UPSTREAM_WATCH_PROFILE="$UP_ROOT/project.json" \
    CLAUDE_CODE_SHELL_PREFIX="$UP_ROOT/runtime/generated/sandbox/sandbox-prefix.sh" \
    node "$TOOL_ROOT/hooks/apply-guard.cjs" <<EOF 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecision // "ERR"' 2>/dev/null
{"tool_name":"Bash","tool_input":{"command":"$cmd"}}
EOF
)"
  if [[ "$got" == "$want" ]]; then pass; else bad "active.json guard $cmd: want $want got ${got:-none}"; fi
done
rm -f "$SLOTS/active.json"

# ------------------------------- apply merges its own verified batch
# With autoMergeAfterApply=true and an empty visualHold, a successful apply must
# reach merge.sh without any human step.
AM_ROOT="$TMP/apply-merge"
make_repo "$AM_ROOT"
mkdir -p "$AM_ROOT/runtime/logs" "$AM_ROOT/runtime/reports" "$AM_ROOT/runtime/locks" \
         "$AM_ROOT/runtime/worktrees" "$AM_ROOT/runtime/generated/sandbox" \
         "$AM_ROOT/runtime/generated/settings"
write_profile "$AM_ROOT/project.json" selftest-automerge "$AM_ROOT/project" "$AM_ROOT/runtime"
jq '.modules = {apply: {enabled: true}, merge: {enabled: true}}
    | .policy.autoMergeAfterApply = true
    | .policy.visualHold = []
    | .targets = {x: {ecosystem: "npm", package: "x"}}' \
  "$AM_ROOT/project.json" > "$AM_ROOT/project.json.tmp"
mv "$AM_ROOT/project.json.tmp" "$AM_ROOT/project.json"
printf '{"enabled":true,"autoApply":true,"autoMergeToMain":true,"targets":{}}\n' \
  > "$AM_ROOT/runtime/state.json"
printf -- '- 2026-12-03 | x | 1.0.1 | apply | selftest\n' > "$AM_ROOT/runtime/decisions.md"
# A record the guard/merge will accept; apply is stubbed out by an empty batch.
jq -n '{batch:"frontend", branch:"upstream-watch/frontend-20260103-000000",
        targets:["x"], versions:{x:"1.0.1"}, status:"ok"}' \
  > "$AM_ROOT/runtime/reports/apply-frontend-20260103-000000.json"

# No pending apply work => apply must exit 0 and must NOT print a merge.
run_capture apply-no-work env UPSTREAM_WATCH_PROFILE="$AM_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/apply.sh"
if grep -q '开始合并' "$TMP/apply-no-work.out"; then
  bad 'apply started a merge with no batch to apply'
else
  pass
fi

# policy.autoMergeAfterApply=false must suppress the merge even with a batch.
jq '.policy.autoMergeAfterApply = false' "$AM_ROOT/project.json" \
  > "$AM_ROOT/project.json.tmp" && mv "$AM_ROOT/project.json.tmp" "$AM_ROOT/project.json"
run_capture apply-nomerge env UPSTREAM_WATCH_PROFILE="$AM_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/apply.sh"
if grep -q '开始合并' "$TMP/apply-nomerge.out"; then
  bad 'autoMergeAfterApply=false still merged'
else
  pass
fi

# ------------------------------------------------------- render stale plist

RENDER_ROOT="$TMP/render"
make_repo "$RENDER_ROOT"
write_profile "$RENDER_ROOT/project.json" selftest-render "$RENDER_ROOT/project" "$RENDER_ROOT/runtime"
jq '.launchd.labelPrefix = "com.example.selftest"
    | .launchd.labelSuffixes = {watch: "daily"}
    | .launchd.jobs = {watch: {enabled: true, kind: "calendar", hour: 9, minute: 7,
                               script: "bin/watch.sh"}}' \
  "$RENDER_ROOT/project.json" > "$RENDER_ROOT/project.json.tmp"
mv "$RENDER_ROOT/project.json.tmp" "$RENDER_ROOT/project.json"
mkdir -p "$RENDER_ROOT/runtime/generated/launchd"
python3 - "$RENDER_ROOT/runtime/generated/launchd/com.example.selftest.old.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as fh:
    plistlib.dump({"Label": "com.example.selftest.old"}, fh)
PY

run_capture render env UPSTREAM_WATCH_PROFILE="$RENDER_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/render-runtime.sh"
if [[ -f "$RENDER_ROOT/runtime/generated/launchd/com.example.selftest.daily.plist" ]]; then
  pass
else
  bad 'render did not create the enabled plist'
fi
if [[ ! -f "$RENDER_ROOT/runtime/generated/launchd/com.example.selftest.old.plist" ]]; then
  pass
else
  bad 'render kept a stale plist'
fi
has 'render labels file' "$RENDER_ROOT/runtime/generated/launchd/labels.txt" 'com.example.selftest.daily'

FAKEBIN="$RENDER_ROOT/fakebin"
mkdir -p "$FAKEBIN" "$RENDER_ROOT/home"
cat > "$FAKEBIN/launchctl" <<'SH'
#!/bin/sh
echo "$@" >> "$LAUNCHCTL_LOG"
if [ "$1" = "list" ]; then
  printf '%s\t%s\t%s\n' '-' '0' 'com.example.selftest.old'
  printf '%s\t%s\t%s\n' '-' '0' 'com.example.selftest.daily'
fi
exit 0
SH
chmod +x "$FAKEBIN/launchctl"
LAUNCHCTL_LOG="$RENDER_ROOT/launchctl.log"
run_capture launchd-install env HOME="$RENDER_ROOT/home" PATH="$FAKEBIN:$PATH" \
  LAUNCHCTL_LOG="$LAUNCHCTL_LOG" UPSTREAM_WATCH_PROFILE="$RENDER_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/launchd.sh" install
has 'launchd prune log' "$LAUNCHCTL_LOG" 'com.example.selftest.old'
has 'launchd removed stale' "$TMP/launchd-install.out" 'removed stale com.example.selftest.old'
if [[ -f "$RENDER_ROOT/home/Library/LaunchAgents/com.example.selftest.daily.plist" ]]; then
  pass
else
  bad 'launchd install did not install the enabled plist'
fi

# -------------------------------------------------------------- rollback

RB_ROOT="$TMP/rb"
make_repo "$RB_ROOT"
git -C "$RB_ROOT/project" fetch origin main >/dev/null 2>&1
git -C "$RB_ROOT/project" merge --ff-only origin/main >/dev/null 2>&1
RB_SHA="$(git -C "$RB_ROOT/project" rev-parse HEAD)"
write_profile "$RB_ROOT/project.json" selftest-rollback "$RB_ROOT/project" "$RB_ROOT/runtime"
mkdir -p "$RB_ROOT/runtime/logs" "$RB_ROOT/runtime/generated/sandbox"
: > "$RB_ROOT/runtime/generated/sandbox/upstream-watch-local.sb"
: > "$RB_ROOT/runtime/generated/sandbox/upstream-watch-net.sb"
printf '#!/bin/sh\nexit 0\n' > "$RB_ROOT/runtime/generated/sandbox/sandbox-run.sh"
chmod +x "$RB_ROOT/runtime/generated/sandbox/sandbox-run.sh"

run_capture rollback env UPSTREAM_WATCH_PROFILE="$RB_ROOT/project.json" \
  bash "$TOOL_ROOT/bin/rollback.sh" "$RB_SHA"
has 'rollback verification output' "$TMP/rollback.out" '验证通过，未推送'
if grep -q 'unbound variable' "$TMP/rollback.out" 2>/dev/null; then
  bad 'rollback.sh hit an unbound variable'
else
  pass
fi
if [[ -d "$RB_ROOT/runtime/rollback-worktree" ]]; then
  pass
else
  bad 'rollback.sh did not create the rollback worktree'
fi

# --- multibyte variable adjacency (the bug that broke apply for 3 days) ------
# A bare $VAR immediately followed by a non-ASCII byte is parsed as part of the
# name and explodes under set -u. Scan every shell file in the repo.
MB_HITS="$(python3 - "$TOOL_ROOT" <<'PYEOF'
import re, sys
from pathlib import Path
root = Path(sys.argv[1])
pat = re.compile(r'(?<!\$)\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7f])')
hits = []
for p in sorted(list((root / "bin").rglob("*.sh")) + list((root / "hooks").rglob("*.sh"))):
    for i, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        m = pat.search(line)
        if m:
            hits.append(f"{p.relative_to(root)}:{i}: ${m.group(1)}")
print("\n".join(hits))
PYEOF
)"
if [[ -z "$MB_HITS" ]]; then
  pass
else
  bad "multibyte variable adjacency: $MB_HITS"
fi

# --- fail-closed behaviour --------------------------------------------------
# Corrupt state.json must stop watch/apply/merge instead of looking "disabled".
CS_ROOT="$TMP/corrupt-state"
make_repo "$CS_ROOT"
mkdir -p "$CS_ROOT/runtime/reports" "$CS_ROOT/runtime/logs" "$CS_ROOT/runtime/locks"
printf '{"enabled":tr' > "$CS_ROOT/runtime/state.json"
write_profile "$CS_ROOT/project.json" corrupt "$CS_ROOT/project" "$CS_ROOT/runtime"
for entry in watch apply merge; do
  if env UPSTREAM_WATCH_PROFILE="$CS_ROOT/project.json" bash "$TOOL_ROOT/bin/$entry.sh" \
      >"$TMP/corrupt-$entry.out" 2>&1; then
    bad "$entry.sh exited 0 on corrupt state.json"
  else
    pass
  fi
  has "$entry.sh reports the parse failure" "$TMP/corrupt-$entry.out" 'state.json 无法解析'
done

# Protected-path checker must be fail-closed: 0 hit, 1 clean, other = error.
PP="$(mktemp -d "$TMP/pp.XXXXXX")"
printf '{"git":{"protectedPaths":[]}}' > "$PP/project.json"
printf '.github/workflows/ci.yml\n' | python3 "$TOOL_ROOT/bin/check-protected-paths.py" "$PP/project.json" >/dev/null 2>&1
[[ $? -eq 0 ]] && pass || bad 'protected path hit not reported as rc=0'
printf 'client/package.json\n' | python3 "$TOOL_ROOT/bin/check-protected-paths.py" "$PP/project.json" >/dev/null 2>&1
[[ $? -eq 1 ]] && pass || bad 'clean diff not reported as rc=1'
printf 'client/package.json\n' | python3 "$TOOL_ROOT/bin/check-protected-paths.py" "$PP/missing.json" >/dev/null 2>&1
[[ $? -eq 3 ]] && pass || bad 'checker error not reported as rc=3'

# Web watcher must return nonzero when the checker cannot produce JSON.
WW_ROOT="$TMP/web-fail"
mkdir -p "$WW_ROOT/runtime/logs" "$WW_ROOT/runtime/reports"
cp "$CS_ROOT/project.json" "$WW_ROOT/project.json"
python3 - "$WW_ROOT/project.json" "$WW_ROOT" <<'PYEOF'
import json, sys
path, root = sys.argv[1], sys.argv[2]
d = json.load(open(path))
d["modules"] = {"web": {"enabled": True}}
json.dump(d, open(path, "w"))
PYEOF
mkdir -p "$WW_ROOT/fakebin"
printf '#!/bin/sh\necho "web-watch.py: simulated crash" >&2\nexit 9\n' > "$WW_ROOT/fakebin/python3"
chmod +x "$WW_ROOT/fakebin/python3"
if env UPSTREAM_WATCH_PROFILE="$WW_ROOT/project.json" PATH="$WW_ROOT/fakebin:$PATH" \
   bash "$TOOL_ROOT/bin/web-watch.sh" >"$TMP/web-fail.out" 2>&1; then
  bad 'web-watch.sh exited 0 without a valid checker result'
else
  pass
fi

# agent.sh must define every helper its callers use. A rewrite that drops one
# otherwise fails only at runtime, as a prompt that never finishes.
missing=""
for fn in uw_agent_available uw_rex_slug uw_rex_state_file uw_rex_session_get \
  uw_rex_session_put uw_rex_module_get uw_rex_module_put uw_rex_block_alive \
  uw_rex_session_alive uw_rex_status uw_session_ensure uw_session_prompt uw_session_tail; do
  grep -q "^$fn()" "$TOOL_ROOT/bin/lib/agent.sh" || missing="$missing $fn"
done
[[ -z "$missing" ]] && pass || bad "agent.sh missing:$missing"

# Alert digest must not change just because time passed.
SW_ROOT="$TMP/status-watch"
mkdir -p "$SW_ROOT/runtime/logs" "$SW_ROOT/runtime/reports"
cp "$CS_ROOT/project.json" "$SW_ROOT/project.json"
printf '{"enabled":true,"autoApply":false,"autoMergeToMain":false,"targets":{}}\n' > "$SW_ROOT/runtime/state.json"
: > "$SW_ROOT/runtime/decisions.md"
dg() { env UPSTREAM_WATCH_PROFILE="$SW_ROOT/project.json" bash "$TOOL_ROOT/bin/status-watch.sh" --dry-run 2>&1 | sed -n 's/^digest: //p'; }
D1="$(dg)"; D2="$(dg)"
[[ -n "$D1" && "$D1" == "$D2" ]] && pass || bad "status-watch digest is unstable ($D1 vs $D2)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
exit $((FAIL > 0 ? 1 : 0))
