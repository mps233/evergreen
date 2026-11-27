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
- [ ] Phase 2 — config layer + guard refactor
  - [x] 2a read-only operator layer: `context`/`common`, `status`, `pending`, `decide`, `clean-decisions`, `gc` are profile/runtime driven; staging runtime seeded and tested.
  - [ ] 2b guard-core parameterization and all entry scripts
- [ ] Phase 3 — renderer, generated sandbox profiles/settings/plists
- [ ] Phase 4 — script/prompt port and full tests
- [ ] Phase 5 — La Pluma staging shadow rehearsal
- [ ] Phase 6 — launchd cutover and old herdr retirement
- [ ] Phase 7 — rollback drill, 7-day acceptance, archive/removal

The live system is still the in-project copy. Nothing in launchd or the live runtime has been changed.
