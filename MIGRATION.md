# Standalone extraction — migration ledger

Source tool: `/Users/miaopasi/La-pluma/.agents/upstream-watch` (nested git `dd79e394`).
Target repo: `/Users/miaopasi/Projects/upstream-watch`.
Machine profiles: `~/.config/upstream-watch/projects/<slug>/project.json`.
Runtime: `~/.local/state/upstream-watch/<slug>` (staging now; live after cutover).

## Decisions (2026-11-27)

- Full hardened migration (8–12 engineer-days), not a mechanical path move.
- Tool code lives outside every project; project profiles are machine-local (0600).
- La Pluma is the first profile; activity/research are optional La Pluma modules, not core.
- npm + Go adapters first; unsupported ecosystems fail loudly.
- sandbox-exec remains the backend (macOS-only, fail closed); profiles are generated.
- Launchd gets a new namespace; old jobs stay untouched until cutover.
- Preserve state/decisions/reports and the nested git history; old copy archived after 7 green days.
- New profiles never inherit `autoApply`/`autoMergeToMain`; those remain runtime state.

## Status

- [x] Phase 0 — baseline snapshot: `/Users/miaopasi/Backups/upstream-watch-migration-2026-11-27`
- [x] Phase 1 — standalone repo cloned from `dd79e394` (50 files, fsck clean)
- [x] Phase 2 — config layer + guard refactor
  - [x] 2a read-only operator layer: `context`/`common`, `status`, `pending`, `decide`, `clean-decisions`, `gc` are profile/runtime driven; staging runtime seeded and tested.
  - [x] 2b guard-core parameterized: project/runtime roots, searchRoots, sensitive/protected paths, branch prefix + base branch, npm/go workdirs & scripts, registry, web hosts, generated sandbox prefix all come from the profile.
  - [x] 2b containment: apply runs are bound to one worktree (`UW_APPLY_WORKTREE`, fail closed), pathspec magic/globs rejected, `.git`/`.claude` writes denied, relative git tokens resolved against the project root.
  - [x] 2b entry scripts: apply/merge/daily/apply-on-decision/rollback/watch/activity/research/sync-local-main/sync-installed now source `bin/lib/context.sh` or `common.sh`; no hardcoded project paths remain in bin/ or hooks/.
  - [x] 2c verify/prompt genericization completed in Phase 4.
- [x] Phase 3 — renderer: `bin/render-runtime.sh` + `bin/render-plist.py` generate
  4 sandbox profiles, sandbox-prefix/run wrappers (0500), agent settings, MCP config and
  launchd plists from `sandbox/*.sb.tmpl` + profile; `uw render` / `uw launchd install|uninstall|print`;
  re-render is byte-identical, all four profiles compile, plists pass `plutil -lint`.
- [x] Phase 4 — verify steps come from `verify.merge[]`; `facts.md` rendered per project and passed to agents; core prompts in `prompts/` with per-project appends loaded from the profile; legacy La Pluma copy preserved as `*.append.md`; md refs, settings and sandbox paths all point at `<runtime>/generated`.
- [x] Phase 5 — La Pluma staging shadow rehearsal (2026-11-27)
  - staging single-group watch (`frontend-ui`) produced a real report and proposal; classify/pending flow worked.
  - shadow clone `/tmp/upstream-watch-shadow/repo` + bare remote under the shadow runtime cache: recharts 3.11.1 → 3.11.2 applied, 9/9 checks, commit `6b73838`, merge commit `dae1d17`, 9/9 re-checks, pushed to the shadow remote. Live refs/state hashes unchanged.
  - rehearsal fixed: herdr SessionStart hook vs sandbox, provider auth vs `--setting-sources`, invalid two-arg seatbelt `subpath`, empty `env` prefix, unbound `sync-local-main` ROOT, missing agent profile/worktree env, first-prompt readiness.
- [x] Phase 6 — launchd cutover (2026-11-27 22:13 +0800)
  - new namespace `com.mps233.upstream-watch.la-pluma.*` installed and loaded (5 jobs).
  - legacy `com.mps233.lapluma.*` booted out and persistently disabled, then **removed on 2026-11-27 at the user's request** together with `.agents/upstream-watch`.
  - five legacy plists are archived under `<runtime>/legacy/launchd/`; old code remains in commit `dd79e394`.
  - automatic rollback is no longer available (`cutover.sh --rollback` refuses).
  - legacy watch agents closed; live profile uses `uw` / `uw-apply` prefixes.
- [ ] Phase 7 — rollback drill, 7-day acceptance, archive/removal (acceptance 2026-11-28 → 2026-12-04; first daily 2026-11-28 09:07)
  - [x] local dashboard (`uw dashboard`, 127.0.0.1:8790) and managed web-page sources (fetch/selector/diff/keyword, SSRF guards); added 2026-11-27.
  - [x] hardcode cleanup: git remote/base/branchPrefix come from the profile in every shell script; PATH uses `$HOME`; guard test env comes from `packageManagers.npm.testEnv`; sandbox sensitive paths render from the profile; renderer validates labels/scripts/I/O paths; core prompts, notifications, facts and tests are project-neutral (self-contained fixture).

## Current state (2026-11-28)

Cutover completed 2026-11-27 22:13 +0800. The live profile `la-pluma` now runs from this
standalone repo with runtime `~/.local/state/upstream-watch/la-pluma`; the five
`com.mps233.upstream-watch.la-pluma.*` launchd jobs are loaded. The old in-project copy and
`.agents/upstream-watch` were removed. Phase 7 acceptance runs 2026-11-28 → 2026-12-04;
the first live daily under the new scheduler is 2026-11-28 09:07.
