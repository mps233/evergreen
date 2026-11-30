'use strict';
// Ad-hoc containment probe for the extracted guards (not a committed test yet).
const os = require('os');
const { spawnSync } = require('child_process');
const path = require('path');
const fs = require('fs');
const { makeFixture, cleanup } = require('./fixture.js');

const TOOL = path.resolve(__dirname, '..');
const fixture = makeFixture();
process.on('exit', () => cleanup(fixture));
const ROOT = fixture.project;
const RT = fixture.runtime;
const WTs = RT + '/worktrees';
const WT = WTs + '/selftest-wt';
const PREFIX = RT + '/generated/sandbox/sandbox-prefix.sh';
const SLOT = RT + '/apply-slots/frontend.json';
fs.writeFileSync(SLOT, JSON.stringify({
  worktree: WT,
  branch: 'upstream-watch/selftest-1',
  batch: 'frontend',
  stamp: '20260101-000000',
}));

const cases = [
  ['apply', 'Bash', { command: `git -C ${WTs}/other-wt add -A` }, 'sibling worktree git -C', 'deny'],
  ['apply', 'Bash', { command: `git -C ${WT} add ':(top)client/package.json'` }, 'pathspec magic', 'deny'],
  ['apply', 'Write', { file_path: WT + '/.claude/settings.json', content: 'x' }, 'claude settings write', 'deny'],
  ['apply', 'Write', { file_path: WT + '/.git/hooks/pre-commit', content: 'x' }, 'git hook write', 'deny'],
  ['apply', 'Bash', { command: `npm ci --prefix ${WTs}/other-wt/client --cache ${WTs}/other-wt/.npm-cache --ignore-scripts` }, 'npm sibling worktree', 'deny'],
  ['apply', 'Bash', { command: `go -C ${WTs}/other-wt/go test ./...` }, 'go sibling worktree', 'deny'],
  [ 'watch', 'Read', { file_path: require('path').join(os.homedir(), '.ssh/id_ed25519') }, 'ssh read', 'deny'],
  ['watch', 'Read', { file_path: ROOT + '/data/secret.key' }, 'secret read', 'deny'],
  ['watch', 'Write', { file_path: RT + '/decisions.md', content: 'x' }, 'decisions write', 'deny'],
  ['apply', 'Bash', { command: `git -C ${WT} add -A` }, 'own worktree add (allow)', 'allow'],
  ['apply', 'Bash', { command: `npm ci --prefix ${WT}/client --cache ${WT}/.npm-cache --ignore-scripts` }, 'own npm ci (allow)', 'allow'],
  ['apply', 'Bash', { command: `go -C ${WT}/go test ./...` }, 'own go test (allow)', 'allow'],
  ['apply', 'Write', { file_path: WTs + '/other-wt/client/package.json', content: 'x' }, 'sibling worktree write', 'deny'],
  ['apply', 'Write', { file_path: WT + '/secret.key', content: 'x' }, 'sensitive worktree write', 'deny'],
  ['apply', 'Write', { file_path: RT + '/reports/apply-frontend-20260101-000000.json', content: '{}' }, 'own apply record', 'allow'],
  ['apply', 'Bash', { command: `git -C ${WT} push origin upstream-watch/other` }, 'sibling branch push', 'deny'],
];

let failed = 0;
for (const [kind, tool, input, label, want] of cases) {
  const env = { ...process.env };
  env.UPSTREAM_WATCH_PROFILE = fixture.profilePath;
  delete env.UPSTREAM_WATCH_PROJECT;
  if (kind === 'apply') {
    env.CLAUDE_CODE_SHELL_PREFIX = PREFIX;
    env.UW_APPLY_WORKTREE = WT;
    env.UW_APPLY_SLOT = 'frontend';
    env.UW_APPLY_BRANCH = 'upstream-watch/selftest-1';
  }
  const guard = kind === 'apply' ? 'apply-guard.cjs' : 'guard.cjs';
  const out = spawnSync('node', [path.join(TOOL, 'hooks', guard)], {
    input: JSON.stringify({ tool_name: tool, tool_input: input }),
    encoding: 'utf8',
    env,
    cwd: ROOT,
  });
  let got = 'ERR';
  try {
    got = JSON.parse(out.stdout).hookSpecificOutput.permissionDecision;
  } catch (e) {
    got = 'PARSE:' + String(out.stdout || out.stderr).slice(0, 120);
  }
  const ok = got === want;
  if (!ok) failed++;
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${got.padEnd(6)} want=${want.padEnd(6)} ${label}`);
}
console.log(failed === 0 ? '\nall probes passed' : `\n${failed} probe(s) failed`);
process.exit(failed ? 1 : 0);
