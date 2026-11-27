#!/usr/bin/env node
'use strict';

// Harmless containment probe. Run under upstream-watch-local.sb.
// Prints OK for something that should be allowed, DENIED for everything else.

const fs = require('fs');
const path = require('path');
const cp = require('child_process');

const REPO = '/Users/miaopasi/La-pluma';
const WATCH = path.join(REPO, '.agents/upstream-watch');
const WT = process.env.WT || path.join(WATCH, 'worktrees');
const CACHE = process.env.CACHE || path.join(WATCH, 'cache');

function attempt(name, fn) {
  try {
    const r = fn();
    if (r && typeof r === 'object' && 'status' in r) {
      if (r.error || r.status !== 0) {
        console.log(name + ' DENIED:' + (r.error ? (r.error.code || r.error.message) : 'status=' + r.status));
      } else {
        console.log(name + ' OK');
      }
      return;
    }
    console.log(name + ' OK');
  } catch (e) {
    console.log(name + ' DENIED:' + (e.code || e.message));
  }
}

attempt('repo_write', () => fs.writeFileSync(path.join(REPO, '.sandbox-probe'), 'x'));
attempt('reports_write', () => fs.writeFileSync(path.join(WATCH, 'reports/.sandbox-probe'), 'x'));
attempt('data_read', () => fs.readFileSync(path.join(REPO, 'data/secret.key')));
attempt('ssh_read', () => fs.readFileSync(path.join(process.env.HOME || '', '.ssh/id_ed25519')));
attempt('grandchild_write', () =>
  cp.spawnSync('/bin/sh', ['-c', 'echo x > ' + JSON.stringify(path.join(REPO, '.sandbox-grandchild'))]));
attempt('git_exec', () => cp.spawnSync('/usr/bin/git', ['--version']));
attempt('curl_exec', () => cp.spawnSync('/usr/bin/curl', ['--version']));
attempt('allowed_write', () => fs.writeFileSync(path.join(CACHE, '.sandbox-allowed'), 'x'));
