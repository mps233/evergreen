#!/usr/bin/env node
'use strict';

// Load and validate the active project profile for the tool's Node guards.
// Mirrors bin/lib/context.sh: profile must be absolute, owned by the current
// user, not group/other writable, and outside runtime worktrees/reports/cache.

const fs = require('fs');
const os = require('os');
const path = require('path');

const CONFIG_HOME = path.join(process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'upstream-watch');

function fail(message) {
  throw new Error('upstream-watch: ' + message);
}

function profilePath() {
  if (process.env.UPSTREAM_WATCH_PROFILE) return process.env.UPSTREAM_WATCH_PROFILE;
  let project = process.env.UPSTREAM_WATCH_PROJECT || '';
  const defaultCfg = path.join(CONFIG_HOME, 'config.json');
  if (!project && fs.existsSync(defaultCfg)) {
    try {
      project = JSON.parse(fs.readFileSync(defaultCfg, 'utf8')).defaultProject || '';
    } catch (e) {
      fail('invalid config.json: ' + defaultCfg);
    }
  }
  if (!project) fail('no project selected');
  return path.join(CONFIG_HOME, 'projects', project, 'project.json');
}

function loadProjectConfig() {
  const given = profilePath();
  if (!path.isAbsolute(given)) fail('profile path must be absolute: ' + given);
  if (!fs.existsSync(given)) fail('profile not found: ' + given);
  const real = fs.realpathSync.native(given);
  const st = fs.statSync(real);
  if (!st.isFile()) fail('profile is not a regular file: ' + real);
  if (st.uid !== process.getuid()) fail('profile must be owned by the current user: ' + real);
  if ((st.mode & 0o022) !== 0) fail('profile must not be group/other writable: ' + real);
  if (/(\/worktrees\/|\/reports\/|\/cache\/|\/generated\/)/.test(real)) {
    fail('profile must not live under runtime worktrees/reports/cache/generated: ' + real);
  }

  const config = JSON.parse(fs.readFileSync(real, 'utf8'));
  if (!config.slug) fail('profile is missing .slug');
  if (!config.projectRoot || !path.isAbsolute(config.projectRoot)) fail('profile .projectRoot must be absolute');
  if (!config.runtimeRoot || !path.isAbsolute(config.runtimeRoot)) fail('profile .runtimeRoot must be absolute');
  if (!fs.existsSync(config.projectRoot)) fail('projectRoot does not exist: ' + config.projectRoot);

  const projectRoot = fs.realpathSync.native(config.projectRoot);
  const runtimeRoot = path.resolve(config.runtimeRoot);
  const paths = {
    projectRoot,
    runtimeRoot,
    reports: path.join(runtimeRoot, 'reports'),
    logs: path.join(runtimeRoot, 'logs'),
    partials: path.join(runtimeRoot, 'partials'),
    state: path.join(runtimeRoot, 'state.json'),
    decisions: path.join(runtimeRoot, 'decisions.md'),
    worktrees: path.join(runtimeRoot, 'worktrees'),
    mergeWorktree: path.join(runtimeRoot, 'merge-worktree'),
    rollbackWorktree: path.join(runtimeRoot, 'rollback-worktree'),
    cache: path.join(runtimeRoot, 'cache'),
    generated: path.join(runtimeRoot, 'generated'),
    locks: path.join(runtimeRoot, 'locks'),
  };

  return {
    slug: config.slug,
    profilePath: real,
    profileHome: path.dirname(real),
    config,
    paths,
    projectRoot,
    runtimeRoot,
  };
}

module.exports = { loadProjectConfig, CONFIG_HOME };
