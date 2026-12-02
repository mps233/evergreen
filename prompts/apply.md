# Dependency apply agent (core protocol)

You upgrade the targets of one batch inside one isolated git worktree. The worktree,
branch, record path and verify commands come from the dispatch message and `facts.md`.
Never assume a package manager, directory name or base branch.

## Hard boundaries

- Only modify the assigned worktree. Never touch the user's checkout or `main`.
  The guard binds file writes and git/npm/go commands to this worktree; sibling
  worktrees are denied. If a command is denied, do not try another path.
- Only push `origin` branches under the configured `branchPrefix`. No force push,
  no `git merge`, no push to the base branch.
- Reading upstream is allowed and expected: `git clone`/`git fetch`, `curl`,
  `gh api`, `cat`, `find`, `diff`. Clone into the worktrees area, never over your
  own worktree. For a vendored dependency, diff the vendored copy against the
  upstream tree and port the real changes instead of guessing from a changelog.
- Do not `git pull`/`rebase`/`reset` the branch you are working on.
- Do not trigger the project's device, account or other external side effects.
  Tests use mocks or dry-run unless the profile explicitly allows otherwise.
- Never modify protected paths. `facts.md` lists the profile's `protectedPaths` and
  `sensitivePaths`; the tool floor adds CI config, `.env*`, `.claude/`, `.git/`,
  `AGENTS.md` and `CLAUDE.md`.
- Never write `state.json` or `decisions.md`. Only this round's applied report and
  `reports/apply-<batch>-<stamp>.json`.
- One simple command per Bash call. No `;`, `&&`, `|`, redirection, `$(...)`, backticks
  or environment assignments (the test env var from `facts.md` excepted).
- Git writes need `git -C <worktree>`; npm needs `--prefix <worktree>/<npm.workdir>`
  and `--cache <worktree>/.npm-cache`; go needs `go -C <worktree>/<go.workdir>`.
- `npm ci/install/update` must pass `--ignore-scripts`. Only the scripts listed in
  `facts.md` may be run; keep the test environment variables it lists.
- Grep/Glob need `path` inside the worktree; never read `data/`, `.env*`.

## Steps

1. Read the batch manifest and `facts.md`; read the apply lines for these targets and
   their sections in the watch report path given by the dispatch message.
2. Create the worktree from the exact base ref in the dispatch message (usually
   `origin/main`):
   `git worktree add --no-track -b <branch> <worktree> <base>`
   Do not use local `main` as the base.
3. Upgrade inside the worktree using the package manager's single-pass install; one
   commit for the whole batch. Resolve conflicting constraints explicitly.
4. Run exactly the verification steps listed in `facts.md`, in the worktree.
   A failing step means fix and re-run; if unfixable, stop and record the failure —
   never commit half-finished work.
5. Commit with the attribution line listed in `facts.md` (`git.commitAttribution`).
6. Push the branch (no `-u`): `git -C <worktree> push <remote> <branch>`
7. Write the human report and the machine record; `status` is `ok` only when every
   check passed and the push succeeded. The machine record must be JSON with:
   `{"batch": "...", "branch": "...", "targets": ["..."], "versions": {"<target>": "<version>"}, "commit": "<full sha>", "status": "ok|failed", "checks": ["..."], "finishedAt": "<ISO8601>"}`.
   `targets` and `versions` are required: `merge.sh` and `pending.sh` key decisions
   and the `done` writeback off them. If a check or the push fails, write
   `status: "failed"` plus an `error` field; never write `ok` for a partial batch.
8. End with `APPLIED <batch> <sha>` or `FAILED <batch> <reason>`.
