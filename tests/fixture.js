'use strict';
// Self-contained project/runtime fixture for guard tests. No machine-local
// project or profile is required.

const fs = require('fs');
const os = require('os');
const path = require('path');

function makeFixture() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'uw-fixture-'));
  const project = path.join(root, 'project');
  const runtime = path.join(root, 'runtime');
  for (const dir of ['data', 'client/src', 'go', '.git', '.github']) {
    fs.mkdirSync(path.join(project, dir), { recursive: true });
  }
  for (const dir of ['reports', 'worktrees', 'cache', 'generated/sandbox', 'logs', 'locks', 'apply-slots']) {
    fs.mkdirSync(path.join(runtime, dir), { recursive: true });
  }
  fs.writeFileSync(path.join(project, 'data/secret.key'), 'fixture\n');
  fs.writeFileSync(path.join(project, 'client/package.json'), '{}\n');
  fs.writeFileSync(path.join(project, 'client/package-lock.json'), '{"packages":{}}\n');
  fs.writeFileSync(path.join(project, 'go/go.mod'), 'module example.test/fixture\n\ngo 1.27\n');

  const profile = {
    slug: 'selftest',
    displayName: 'Selftest',
    projectRoot: project,
    runtimeRoot: runtime,
    git: {
      remote: 'origin',
      baseBranch: 'main',
      branchPrefix: 'upstream-watch/',
      syncLocalMain: false,
      protectedPaths: ['data/', 'go/build/', 'go/Dockerfile', 'docker-compose.yml', 'docker-compose.yaml'],
      commitAttribution: 'Co-Authored-By: Test <test@example.invalid>',
    },
    packageManagers: {
      npm: {
        workdir: 'client',
        lockfile: 'client/package-lock.json',
        scripts: ['lint', 'type-check', 'test', 'test:coverage', 'build', 'format'],
        testEnv: { NODE_OPTIONS: '--no-experimental-webstorage' },
      },
      go: { workdir: 'go', manifest: 'go/go.mod' },
    },
    policy: {
      searchRoots: ['client', 'go'],
      sensitivePaths: ['data/', 'secret.key', '.env*'],
      denyAutoApply: ['MaaCore'],
      visualHold: [],
      web: {
        activityHosts: ['ak.hypergryph.com', 'www.ak.hypergryph.com', 'prts.wiki', 'www.prts.wiki'],
        researchHosts: ['github.com', 'raw.githubusercontent.com', 'www.npmjs.com',
          'registry.npmjs.org', 'pkg.go.dev', 'proxy.golang.org', 'maa.plus', 'docs.maa.plus'],
      },
    },
    herdr: {
      workspace: 'fixture',
      tabs: { watch: 'Watch', apply: 'Apply', activity: 'Activity', research: 'Research' },
      agentPrefix: 'uw-test',
      applyAgentPrefix: 'uw-test-apply',
    },
    launchd: { labelPrefix: 'com.example.upstream-watch', labelSuffixes: {}, jobs: {} },
    modules: {
      watch: { enabled: true },
      apply: { enabled: true },
      merge: { enabled: true },
      activity: { enabled: false },
      research: { enabled: false },
      statusWatch: { enabled: false },
      gc: { enabled: false },
      rollback: { enabled: false },
    },
    targets: {},
    groups: {},
    verify: { merge: [] },
  };
  const profilePath = path.join(root, 'project.json');
  fs.writeFileSync(profilePath, JSON.stringify(profile, null, 2) + '\n', { mode: 0o600 });
  fs.chmodSync(profilePath, 0o600);
  process.env.UPSTREAM_WATCH_PROFILE = profilePath;
  delete process.env.UPSTREAM_WATCH_PROJECT;
  return { root, project, runtime, profilePath };
}

function cleanup(fixture) {
  if (fixture && fixture.root) fs.rmSync(fixture.root, { recursive: true, force: true });
}

module.exports = { makeFixture, cleanup };
