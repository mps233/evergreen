'use strict';

// Shared PreToolUse policy engine for the upstream-watch agents.
//
// Design rules:
// - Fail closed: parse errors, unknown tools, unknown flags and unreadable paths deny.
// - The shell string is lexed once; every operator (`; & | < > $ ` ( ) { } newline`)
//   outside single quotes is rejected, so one tool call can only run one simple command.
// - Every command has an explicit flag allowlist; dangerous options such as
//   --output, --pre, -XPOST, -f/-F, --no-index, --force-with-lease are not listed.
// - Path arguments are resolved (realpath, `..` rejected) and confined to the policy root.
//   data/, .env* and secret.key are never readable by an agent.
// - The guards never trust the agent's cwd: apply writes require explicit
//   `git -C <worktree>`, `npm --prefix <worktree>/client`, `go -C <worktree>/go`.

const path = require('path');
const fs = require('fs');

const { loadProjectConfig } = require('./project-config.cjs');

let CONFIG = null;
let CONFIG_ERROR = null;
try {
  CONFIG = loadProjectConfig();
} catch (e) {
  CONFIG_ERROR = e;
}

const TOOL_ROOT = path.resolve(__dirname, '../..');
const ROOT = CONFIG ? CONFIG.projectRoot : '';
const WATCH = CONFIG ? CONFIG.runtimeRoot : '';
const REPORTS = CONFIG ? CONFIG.paths.reports : '';
const WORKTREES = CONFIG ? CONFIG.paths.worktrees : '';
const PROFILE_HOME = CONFIG ? CONFIG.profileHome : '';
const SANDBOX_PREFIX = CONFIG
  ? path.join(CONFIG.paths.generated, 'sandbox', 'sandbox-prefix.sh')
  : '';
// Stable per-agent identity; the slot file is rewritten each round with the
// current worktree/branch. This keeps fixed apply sessions safe to reuse.
const APPLY_SLOT = process.env.UW_APPLY_SLOT || '';
const APPLY_BRANCH = process.env.UW_APPLY_BRANCH || '';

const GIT_CFG = (CONFIG && CONFIG.config.git) || {};
const REMOTE = GIT_CFG.remote || 'origin';
const BASE_BRANCH = REMOTE + '/' + (GIT_CFG.baseBranch || 'main');
const BRANCH_PREFIX = GIT_CFG.branchPrefix || 'upstream-watch/';
const BRANCH_RE = new RegExp(
  '^' + BRANCH_PREFIX.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '[A-Za-z0-9._-]+$'
);

const PM = (CONFIG && CONFIG.config.packageManagers) || {};
const NPM_WORKDIR = (PM.npm && PM.npm.workdir) || 'client';
const GO_WORKDIR = (PM.go && PM.go.workdir) || 'go';
const NPM_SCRIPTS = new Set((PM.npm && PM.npm.scripts) || [
  'lint', 'type-check', 'test', 'test:coverage', 'build', 'format',
]);
const NPM_REGISTRY = ((PM.npm && PM.npm.registry) || 'https://registry.npmjs.org').replace(/\/+$/, '');
const TEST_ENV_ASSIGNMENTS = new Set(
  Object.entries((PM.npm && PM.npm.testEnv) || {}).map(([k, v]) => `${k}=${v}`)
);

const POLICY = (CONFIG && CONFIG.config.policy) || {};
const DEFAULT_SENSITIVE = [
  'secret.key', '.env*', '.git/', '.git-credentials', '.netrc', '.npmrc',
  '.pypirc', '*.pem', '*.key', 'id_*', 'credentials*', '.docker/config.json',
  '.kube/config',
];
const SENSITIVE_PATTERNS = DEFAULT_SENSITIVE.concat(POLICY.sensitivePaths || []);
const DEFAULT_PROTECTED = [
  '.github/', '.git/', '.claude/', '.agents/', 'AGENTS.md', 'CLAUDE.md',
  '.mcp.json', '.env*',
];
const PROTECTED_PATTERNS = DEFAULT_PROTECTED.concat(GIT_CFG.protectedPaths || []);
const SEARCH_ROOTS = (POLICY.searchRoots || []).map((p) =>
  path.isAbsolute(p) ? p : path.join(ROOT, p)
);

const ACTIVITY_HOSTS = new Set((POLICY.web && POLICY.web.activityHosts) || []);
const RESEARCH_HOSTS = new Set((POLICY.web && POLICY.web.researchHosts) || []);

function deny(reason) {
  return { ok: false, reason: String(reason || 'denied') };
}
function allow(reason) {
  return { ok: true, reason: String(reason || 'allowed') };
}

function abs(p) {
  return path.resolve(String(p || ''));
}

function real(p) {
  const a = abs(p);
  // Resolve the longest existing ancestor so paths below a symlinked parent
  // (e.g. /var -> /private/var) compare correctly even before they exist.
  let cur = a;
  const tail = [];
  for (;;) {
    try {
      return path.join(fs.realpathSync.native(cur), ...tail.reverse());
    } catch (e) {
      const parent = path.dirname(cur);
      if (parent === cur) return a;
      tail.push(path.basename(cur));
      cur = parent;
    }
  }
}

const REAL_ROOT = real(ROOT);
const REAL_REPORTS = real(REPORTS);
const REAL_WORKTREES = real(WORKTREES);
const READ_ROOTS = [ROOT, WATCH, TOOL_ROOT, PROFILE_HOME].filter(Boolean).map(real);

function under(parent, p) {
  const r = real(p);
  const q = real(parent);
  return r === q || r.startsWith(q + path.sep);
}

function relMatch(rel, pattern) {
  const norm = rel.split(path.sep).join('/');
  if (pattern.endsWith('/')) {
    const p = pattern.slice(0, -1);
    return norm === p || norm.startsWith(pattern);
  }
  if (pattern.startsWith('*.')) return path.posix.basename(norm).endsWith(pattern.slice(1));
  if (pattern.endsWith('*')) return path.posix.basename(norm).startsWith(pattern.slice(0, -1));
  if (pattern.includes('/')) return norm === pattern || norm.startsWith(pattern + '/');
  return path.posix.basename(norm) === pattern;
}

function reEscape(value) {
  return String(value).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function isSensitiveRel(rel) {
  const norm = rel.split(path.sep).join('/');
  const seg = norm.split('/');
  if (seg.includes('.git') || seg.includes('.claude')) return true;
  return SENSITIVE_PATTERNS.some((p) => relMatch(norm, p));
}

function isSensitive(p) {
  const r = real(p);
  if (!under(REAL_ROOT, r)) return false;
  return isSensitiveRel(path.relative(REAL_ROOT, r));
}

function protectedRel(rel) {
  const norm = rel.split(path.sep).join('/');
  return PROTECTED_PATTERNS.some((p) => relMatch(norm, p));
}

function readable(p) {
  if (!p) return false;
  const s = String(p);
  if (s.startsWith('~')) return false;
  if (/(^|[\\/])\.\.([\\/]|$)/.test(s)) return false;
  const r = real(s);
  if (!READ_ROOTS.some((root) => under(root, r))) return false;
  if (under(REAL_ROOT, r) && isSensitive(r)) return false;
  return true;
}

function searchRootHint() {
  if (!SEARCH_ROOTS.length) return 'a project subdirectory';
  return SEARCH_ROOTS.map((p) => path.relative(ROOT, p) || p).join(', ');
}

// A search root must be a real subdirectory and (when configured) inside one of
// the profile's searchRoots; the project root would sweep data/ and .env*.
function searchRootOk(p) {
  if (!readable(p)) return false;
  const r = real(p);
  if (r === REAL_ROOT) return false;
  if (under(REAL_ROOT, r) && isSensitive(r)) return false;
  if (under(REAL_WORKTREES, r)) return inOwnWorktree(r);
  if (SEARCH_ROOTS.length && !SEARCH_ROOTS.some((root) => under(root, r))) return false;
  return true;
}

function lex(command) {
  const argv = [];
  const s = String(command || '');
  let cur = '';
  let has = false;
  let quote = null;

  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (quote === "'") {
      if (c === "'") { quote = null; continue; }
      cur += c; has = true; continue;
    }
    if (quote === '"') {
      if (c === '"') { quote = null; continue; }
      if (c === '\\') return deny('backslash inside double quotes denied');
      if (c === '$' || c === '`') return deny('expansion inside double quotes denied');
      cur += c; has = true; continue;
    }
    if (c === "'") { quote = "'"; has = true; continue; }
    if (c === '"') { quote = '"'; has = true; continue; }
    if (c === '\\') return deny('backslash outside quotes denied');
    if ('`$(){};&|<>'.includes(c) || c === '\n' || c === '\r') {
      return deny('shell operator denied: ' + JSON.stringify(c));
    }
    if (/\s/.test(c)) {
      if (has) { argv.push(cur); cur = ''; has = false; }
      continue;
    }
    cur += c; has = true;
  }

  if (quote) return deny('unterminated quote denied');
  if (has) argv.push(cur);
  if (!argv.length) return deny('empty command denied');

  // Only assignments declared in packageManagers.npm.testEnv are allowed.
  while (argv.length && TEST_ENV_ASSIGNMENTS.has(argv[0])) argv.shift();
  if (argv.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(argv[0])) {
    return deny('environment assignment denied: ' + argv[0]);
  }
  if (!argv.length) return deny('missing command after environment assignment');

  for (const t of argv) {
    if (t.startsWith('~')) return deny('tilde expansion denied');
  }
  return { ok: true, argv };
}

function firstBadFlag(args, flags, values) {
  const flagSet = new Set(flags || []);
  const valueSet = new Set(values || []);
  for (const a of args) {
    if (!a.startsWith('-') || a === '-') continue;
    if (/^-\d+$/.test(a)) continue;
    const eq = a.indexOf('=');
    const name = eq >= 0 ? a.slice(0, eq) : a;
    if (flagSet.has(name) || valueSet.has(name)) continue;
    if (valueSet.has(name.slice(0, 2))) continue;
    // Combined short flags such as -rn / -la / -am: every letter must be allowed.
    if (/^-[A-Za-z]+$/.test(a)) {
      const chars = a.slice(1).split('');
      if (chars.every((ch) => flagSet.has('-' + ch) || valueSet.has('-' + ch))) continue;
    }
    return a;
  }
  return null;
}

/* ------------------------------------------------------------------ git */

const GIT_READ_SUBS = new Set([
  'log', 'show', 'diff', 'status', 'ls-remote', 'rev-parse', 'describe',
]);

const GIT_READ_FLAGS = [
  '--', '--oneline', '--stat', '--name-only', '--name-status', '--no-color',
  '--graph', '--reverse', '--decorate', '--short', '--porcelain', '--branch',
  '--cached', '--staged', '--check', '--word-diff', '--tags', '--always',
  '--long', '--dirty', '--quiet', '--verify', '--is-inside-work-tree',
  '--show-toplevel', '--abbrev-ref', '--symbolic', '--heads', '--refs',
  '--exit-code', '--get-url', '--symref', '--match', '--exclude', '--no-patch',
  '--raw', '--numstat', '-p', '-s',
];
const GIT_READ_VALUES = [
  '--max-count', '-n', '--since', '--until', '--author', '--grep', '--date',
  '--pretty', '--format', '--abbrev', '--unified', '-U', '--context',
  '--diff-filter',
];

function gitTokenError(a) {
  if (a.startsWith('-')) return null;
  if (a.startsWith('~')) return 'tilde path denied';
  if (/(^|[\\/])\.\.([\\/]|$)/.test(a)) return 'parent path denied';
  const colon = a.indexOf(':');
  if (colon >= 0) {
    const p = a.slice(colon + 1);
    if (p && !readable(p)) return 'git tree path denied: ' + p;
    return null;
  }
  if (a.startsWith('/')) return readable(a) ? null : 'absolute path denied: ' + a;
  if (isSensitive(path.join(ROOT, a))) return 'sensitive path denied: ' + a;
  return null;
}

function gitRead(args, kind) {
  let i = 0;
  if (args[0] === '-C') {
    const p = args[1];
    if (!p || !readable(p)) return deny('git -C outside repo denied');
    if (kind === 'apply' && under(REAL_WORKTREES, real(p)) && !inOwnWorktree(p)) {
      return deny('git -C outside own worktree denied');
    }
    i = 2;
  }
  const sub = args[i];
  if (!GIT_READ_SUBS.has(sub)) return deny('git subcommand denied: ' + (sub || '(none)'));
  const rest = args.slice(i + 1);
  const bad = firstBadFlag(rest, GIT_READ_FLAGS, GIT_READ_VALUES);
  if (bad) return deny('git flag denied: ' + bad);

  if (sub === 'ls-remote') {
    for (const a of rest) {
      if (a.startsWith('-')) continue;
      if (!/^[A-Za-z0-9._-]+$/.test(a) && !/^(https?|ssh|git):\/\//.test(a) && !/^git@[^:]+:/.test(a)) {
        return deny('git remote denied: ' + a);
      }
    }
    return allow('git ls-remote');
  }

  for (const a of rest) {
    if (a.startsWith('-')) continue;
    const err = gitTokenError(a);
    if (err) return deny(err);
  }
  return allow('git ' + sub);
}

function gitAdd(rest, wt) {
  const bad = firstBadFlag(rest, ['--', '-A', '--all', '-u', '--update', '-N', '--intent-to-add'], []);
  if (bad) return deny('git add flag denied: ' + bad);
  for (const a of rest) {
    if (a.startsWith('-')) continue;
    if (a.startsWith(':')) return deny('git add pathspec magic denied: ' + a);
    if (/[*?\[\]{}]/.test(a)) return deny('git add glob denied: ' + a);
    if (/(^|[\\/])\.\.([\\/]|$)/.test(a)) return deny('git add parent path denied: ' + a);
    const resolved = a.startsWith('/') ? a : path.resolve(real(wt), a);
    if (!inOwnWorktree(resolved)) return deny('git add path outside own worktree: ' + a);
    const inner = path.relative(real(wt), resolved).split(path.sep).join('/');
    if (isSensitiveRel(inner)) return deny('git add sensitive path denied: ' + a);
    if (protectedRel(inner)) return deny('git add protected path denied: ' + a);
  }
  return allow('git add');
}

function gitCommit(rest) {
  const bad = firstBadFlag(
    rest,
    ['--', '-m', '--message', '-a', '--all', '--allow-empty', '--no-edit', '--author'],
    ['-m', '--message', '--author']
  );
  if (bad) return deny('git commit flag denied: ' + bad);
  return allow('git commit');
}

function gitPush(rest) {
  const bad = firstBadFlag(rest, [], []);
  if (bad) return deny('git push flag denied: ' + bad);
  const pos = rest.filter((a) => !a.startsWith('-'));
  if (pos[0] !== REMOTE) return deny('git push remote must be ' + REMOTE);
  if (pos.length < 2) return deny('git push requires an explicit ' + BRANCH_PREFIX + '* refspec');
  for (const r of pos.slice(1)) {
    if (r.includes('+') || r.includes('..') || r.includes('^') || r.includes('*')) {
      return deny('git push refspec denied: ' + r);
    }
    const colon = r.indexOf(':');
    const src = colon >= 0 ? r.slice(0, colon) : r;
    if (!BRANCH_RE.test(src)) {
      return deny('git push source denied: ' + r);
    }
    const slot = applySlot();
    const expected = (slot && slot.branch) || APPLY_BRANCH;
    if (expected && src !== expected) {
      return deny('git push source must be ' + expected);
    }
    if (colon >= 0) {
      const dst = r.slice(colon + 1);
      if (dst !== 'refs/heads/' + src) return deny('git push destination denied: ' + r);
    }
  }
  return allow('git push');
}

function gitWorktree(rest) {
  const action = rest[0];
  if (action === 'list') return allow('git worktree list');
  if (action === 'add') {
    const bi = rest.indexOf('-b');
    if (bi < 0) return deny('git worktree add requires -b ' + BRANCH_PREFIX + '*');
    const branch = rest[bi + 1] || '';
    if (!BRANCH_RE.test(branch)) {
      return deny('worktree branch must be ' + BRANCH_PREFIX + '*');
    }
    if (rest.some((a) => a.startsWith('-') && a !== '-b' && a !== '--no-track')) {
      return deny('git worktree add flag denied');
    }
    if (!rest.includes('--no-track')) {
      return deny('git worktree add requires --no-track (sandbox denies .git/config writes)');
    }
    const positional = rest.slice(1).filter((a) => !a.startsWith('-') && a !== branch);
    const pathArg = positional[0];
    const base = positional[1];
    if (!pathArg || !inOwnWorktree(pathArg)) {
      return deny('worktree path must be the apply worktree');
    }
    if (/\s/.test(pathArg)) return deny('worktree path with whitespace denied');
    const slot = applySlot();
    if (slot && branch !== slot.branch) {
      return deny('worktree branch must be ' + slot.branch);
    }
    if (base !== BASE_BRANCH) return deny('worktree base must be ' + BASE_BRANCH);
    return allow('git worktree add');
  }
  if (action === 'remove') {
    const bad = firstBadFlag(rest.slice(1), ['--force'], []);
    if (bad) return deny('git worktree remove flag denied: ' + bad);
    const p = rest.slice(1).find((a) => !a.startsWith('-'));
    if (!p || !inOwnWorktree(p)) return deny('worktree remove outside own worktree denied');
    return allow('git worktree remove');
  }
  return deny('git worktree action denied: ' + (action || '(none)'));
}

function gitApply(args) {
  let i = 0;
  let wt = null;
  if (args[0] === '-C') {
    wt = args[1];
    if (!wt) return deny('git -C missing path');
    i = 2;
  }
  const sub = args[i];
  const rest = args.slice(i + 1);

  if (GIT_READ_SUBS.has(sub)) {
    if (wt && !readable(wt)) return deny('git -C outside repo denied');
    return gitRead(args, 'apply');
  }
  // worktree add/remove validate their own target path and branch, so -C is optional.
  if (sub === 'worktree') return gitWorktree(rest);
  // clone takes its own destination; fetch/pull are read-only and may run
  // inside the worktree or the project without -C.
  if (sub === 'clone' || sub === 'fetch' || sub === 'pull') {
    const net = gitNetwork([sub, ...rest]);
    if (net) return net;
  }
  if (!wt) return deny('git ' + (sub || '(none)') + ' requires -C <worktree>');
  if (!inOwnWorktree(wt)) return deny('git -C must be the apply worktree');

  if (sub === 'add') return gitAdd(rest, wt);
  if (sub === 'commit') return gitCommit(rest);
  if (sub === 'push') return gitPush(rest);
  {
    const net = gitNetwork([sub, ...rest]);
    if (net) return net;
  }
  if (sub === 'branch') {
    return rest.length === 1 && rest[0] === '--show-current'
      ? allow('git branch')
      : deny('git branch write denied');
  }
  return deny('git subcommand denied: ' + (sub || '(none)'));
}

/* ------------------------------------------------------------------- gh */

function ghRead(args) {
  const sub = args[0];
  if (sub === 'api') {
    for (let i = 1; i < args.length; i++) {
      const a = args[i];
      if (/^-(X|f|F)/.test(a)) return deny('gh api write flag denied: ' + a);
      if (/^--(method|field|raw-field|input|hostname)(=|$)/.test(a)) {
        return deny('gh api write flag denied: ' + a);
      }
      if (a === '-H' || a === '--header') {
        const v = args[i + 1] || '';
        if (v.startsWith('@')) return deny('gh api header file denied');
        i++;
        continue;
      }
      if (a === '--jq' || a === '-q' || a === '--template' || a === '-t') {
        const v = args[i + 1] || '';
        if (v.startsWith('@')) return deny('gh output template file denied');
        i++;
        continue;
      }
      if (/^--(paginate|slurp|cache|preview)/.test(a) || a === '--paginate' || a === '--slurp') continue;
      if (a.startsWith('-')) return deny('gh api flag denied: ' + a);
    }
    return allow('gh api');
  }
  if (sub === 'search') return allow('gh search');
  if (sub === 'repo') {
    return ['view', 'list'].includes(args[1]) ? allow('gh repo ' + args[1]) : deny('gh repo write denied');
  }
  if (sub === 'release') {
    if (!['view', 'list'].includes(args[1])) return deny('gh release write denied');
    for (const a of args.slice(2)) {
      if (/^--(download|output|dir|archive)(=|$)/.test(a) || a === '-D') {
        return deny('gh release download denied');
      }
    }
    return allow('gh release ' + args[1]);
  }
  return deny('gh subcommand denied: ' + (sub || '(none)'));
}

/* ------------------------------------------------------------------ npm */

function npmRead(args) {
  const sub = args[0];
  if (sub !== 'view' && sub !== 'search') {
    return deny('npm subcommand denied: ' + (sub || '(none)'));
  }
  const bad = firstBadFlag(
    args.slice(1),
    ['--json', '--long', '--parseable', '--offline', '--prefer-online', '--no-description'],
    ['--registry', '--field', '--searchlimit']
  );
  if (bad) return deny('npm flag denied: ' + bad);
  return allow('npm ' + sub);
}

const NPM_SAFE_FLAGS = [
  '--ignore-scripts', '--no-audit', '--no-fund', '--legacy-peer-deps',
  '--save-exact', '--no-save', '-D', '--save-dev', '--save-prod',
  '--save-optional', '--save-peer',
];
function worktreeSubdirOk(p, sub) {
  if (!under(REAL_WORKTREES, p)) return false;
  const rel = path.relative(REAL_WORKTREES, real(p)).split(path.sep);
  if (rel.length < 2) return false;
  return rel.slice(1).join('/') === sub;
}

function npmApply(args) {
  let prefix = null;
  let cache = null;
  let registry = null;
  let ignoreScripts = false;
  const rest = [];

  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '--') { rest.push(a, ...args.slice(i + 1)); break; }
    if (a.startsWith('-') && a !== '-') {
      const eq = a.indexOf('=');
      const name = eq >= 0 ? a.slice(0, eq) : a;
      const inline = eq >= 0 ? a.slice(eq + 1) : null;
      const take = () => (inline !== null ? inline : args[++i]);
      if (name === '--prefix') { prefix = take(); continue; }
      if (name === '--cache') { cache = take(); continue; }
      if (name === '--registry') { registry = take(); continue; }
      if (name === '--ignore-scripts') { ignoreScripts = true; continue; }
      if (NPM_SAFE_FLAGS.includes(name)) continue;
      return deny('npm flag denied: ' + a);
    }
    rest.push(a);
  }

  if (!prefix) return deny('npm requires --prefix <worktree>/' + NPM_WORKDIR);
  if (!worktreeSubdirOk(prefix, NPM_WORKDIR) || !inOwnWorktree(prefix)) {
    return deny('npm --prefix must be <apply worktree>/' + NPM_WORKDIR);
  }

  const sub = rest[0];
  const specs = rest.slice(1);
  if (!['ci', 'install', 'update', 'test', 'run'].includes(sub)) {
    return deny('npm subcommand denied: ' + (sub || '(none)'));
  }

  if (sub === 'ci' || sub === 'install' || sub === 'update') {
    if (!cache) return deny('npm ' + sub + ' requires --cache inside the worktree');
    if (!inOwnWorktree(cache)) return deny('npm --cache must be inside the apply worktree');
    if (!ignoreScripts) {
      return deny('npm ' + sub + ' requires --ignore-scripts (no dependency lifecycle code on the host)');
    }
  }
  if (registry && registry.replace(/\/+$/, '') !== NPM_REGISTRY) {
    return deny('npm --registry must be ' + NPM_REGISTRY);
  }

  if (sub === 'ci') {
    if (specs.length) return deny('npm ci takes no package specs');
    return allow('npm ci');
  }
  if (sub === 'install' || sub === 'update') {
    if (!specs.length) return deny('npm ' + sub + ' requires explicit package@version specs');
    const specRe = /^(@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*@[~^]?[0-9][0-9A-Za-z.+-]*$/i;
    for (const s of specs) {
      if (!specRe.test(s)) return deny('npm package spec denied: ' + s);
    }
    return allow('npm ' + sub);
  }
  if (sub === 'test') return allow('npm test');

  const script = specs[0];
  if (!NPM_SCRIPTS.has(script)) {
    return deny('npm run script denied: ' + (script || '(none)'));
  }
  return allow('npm run ' + script);
}

/* ------------------------------------------------------------------- go */

function goRead(args) {
  let i = 0;
  if (args[0] === '-C') {
    const p = args[1];
    if (!p || !readable(p)) return deny('go -C outside repo denied');
    i = 2;
  }
  if (args[i] !== 'list') return deny('go subcommand denied: ' + (args[i] || '(none)'));
  const rest = args.slice(i + 1);
  if (!rest.includes('-m')) return deny('go list requires -m');
  const allowed = new Set(['-m', '-versions', '-json', '-u', '-mod=readonly']);
  for (const a of rest) {
    if (a.startsWith('-') && !allowed.has(a)) return deny('go flag denied: ' + a);
  }
  return allow('go list -m');
}

function goApply(args) {
  if (args[0] !== '-C') return deny('go requires -C <worktree>/go');
  const wt = args[1];
  if (!wt || !worktreeSubdirOk(wt, GO_WORKDIR) || !inOwnWorktree(wt)) {
    return deny('go -C must be <apply worktree>/' + GO_WORKDIR);
  }
  const sub = args[2];
  const rest = args.slice(3);

  if (sub === 'test' || sub === 'vet' || sub === 'build') {
    const flags = [
      '-v', '-run', '-count', '-timeout', '-short', '-race', '-cover', '-json',
      '-tags', '-p', '-parallel', '-shuffle', '-failfast', '-bench', '-benchtime',
      '-mod', '-trimpath',
    ];
    const values = ['-run', '-count', '-timeout', '-tags', '-p', '-parallel', '-bench', '-benchtime', '-mod'];
    const bad = firstBadFlag(rest, flags, values);
    if (bad) return deny('go ' + sub + ' flag denied: ' + bad);
    if (sub === 'build' && rest.some((a) => a === '-o' || a.startsWith('-o='))) {
      return deny('go build -o denied');
    }
    for (const a of rest) {
      if (!a.startsWith('-') && a.startsWith('/')) return deny('go package path denied: ' + a);
    }
    return allow('go ' + sub);
  }

  if (sub === 'get') {
    const bad = firstBadFlag(rest, ['-u', '-d'], []);
    if (bad) return deny('go get flag denied: ' + bad);
    const specs = rest.filter((a) => !a.startsWith('-'));
    if (!specs.length) return deny('go get requires module@version');
    const re = /^[A-Za-z0-9._\/-]+@v[0-9][0-9A-Za-z.+-]*$/;
    for (const s of specs) if (!re.test(s)) return deny('go get spec denied: ' + s);
    return allow('go get');
  }

  if (sub === 'mod') {
    if (rest.length === 1 && rest[0] === 'tidy') return allow('go mod tidy');
    if (rest.length === 1 && rest[0] === 'download') return allow('go mod download');
    if (rest.length === 2 && rest[0] === 'download' && rest[1] === 'all') return allow('go mod download all');
    return deny('go mod subcommand denied: ' + rest.join(' '));
  }

  if (sub === 'list') {
    const bad = firstBadFlag(rest, ['-m', '-versions', '-json', '-u'], []);
    if (bad) return deny('go list flag denied: ' + bad);
    return allow('go list');
  }

  return deny('go subcommand denied: ' + (sub || '(none)'));
}

/* ----------------------------------------------------- read helpers */

const RG_FLAGS = [
  '-n', '--line-number', '-i', '--ignore-case', '-l', '--files-with-matches',
  '-o', '--only-matching', '-w', '--word-regexp', '-c', '--count', '-S',
  '--smart-case', '-U', '--multiline', '--hidden', '--no-ignore', '--files',
  '--json', '--column', '-F', '--fixed-strings', '-v', '--invert-match',
  '-q', '--quiet', '--no-messages', '--no-heading', '--heading',
  '--with-filename', '--no-filename', '--color',
];
const RG_VALUES = [
  '-g', '--glob', '-t', '--type', '-T', '--type-not', '-A', '--after-context',
  '-B', '--before-context', '-C', '--context', '-m', '--max-count', '-e',
  '--regexp', '-f', '--file', '--ignore-file', '--type-add', '--max-depth',
  '--replace', '-r',
];

function rgRead(args) {
  const pos = [];
  const files = [];
  let hasFiles = false;
  let hasE = false;

  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '--') { pos.push(...args.slice(i + 1)); break; }
    if (a.startsWith('-') && a !== '-') {
      const eq = a.indexOf('=');
      const name = eq >= 0 ? a.slice(0, eq) : a;
      const inline = eq >= 0 ? a.slice(eq + 1) : null;
      if (RG_VALUES.includes(name)) {
        const v = inline !== null ? inline : args[++i];
        if (name === '-f' || name === '--file' || name === '--ignore-file') files.push(v);
        if (name === '-e' || name === '--regexp') hasE = true;
        continue;
      }
      if (RG_FLAGS.includes(name) || /^-\d+$/.test(a)) {
        if (name === '--files') hasFiles = true;
        continue;
      }
      if (/^-[A-Za-z]+$/.test(a)) {
        const chars = a.slice(1).split('');
        if (chars.every((ch) => RG_FLAGS.includes('-' + ch) || RG_VALUES.includes('-' + ch))) {
          if (a.includes('f')) {
            // -f in a combined short flag still needs a readable pattern file value.
            files.push(args[++i]);
          }
          continue;
        }
      }
      return deny('rg flag denied: ' + a);
    }
    pos.push(a);
  }

  for (const f of files) if (!readable(f)) return deny('rg pattern file denied: ' + f);
  let paths;
  if (hasFiles || hasE) {
    paths = pos;
  } else {
    if (!pos.length) return deny('rg requires a pattern and a path');
    paths = pos.slice(1);
  }
  if (!paths.length) {
    return deny('rg requires an explicit search root (' + searchRootHint() + '); searching the repo root is denied');
  }
  for (const p of paths) if (!searchRootOk(p)) return deny('rg path denied: ' + p);
  return allow('rg');
}

const GREP_FLAGS = [
  '--', '-r', '-R', '--recursive', '-n', '--line-number', '-i', '--ignore-case',
  '-l', '--files-with-matches', '-c', '--count', '-E', '--extended-regexp',
  '-F', '--fixed-strings', '-w', '--word-regexp', '-q', '--quiet', '-s',
  '--no-messages', '-H', '--with-filename', '-h', '--no-filename', '-o',
  '--only-matching', '-v', '--invert-match', '--color',
];
const GREP_VALUES = [
  '-A', '-B', '-C', '-m', '--max-count', '--include', '--exclude',
  '--exclude-dir', '-f', '--file',
];

function grepRead(args) {
  const pos = [];
  const files = [];
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '--') { pos.push(...args.slice(i + 1)); break; }
    if (a.startsWith('-') && a !== '-') {
      const eq = a.indexOf('=');
      const name = eq >= 0 ? a.slice(0, eq) : a;
      const inline = eq >= 0 ? a.slice(eq + 1) : null;
      if (GREP_VALUES.includes(name)) {
        const v = inline !== null ? inline : args[++i];
        if (name === '-f' || name === '--file') files.push(v);
        continue;
      }
      if (GREP_FLAGS.includes(name) || /^-\d+$/.test(a)) continue;
      if (/^-[A-Za-z]+$/.test(a)) {
        const chars = a.slice(1).split('');
        if (chars.every((ch) => GREP_FLAGS.includes('-' + ch) || GREP_VALUES.includes('-' + ch))) {
          if (a.includes('f')) {
            files.push(args[++i]);
          }
          continue;
        }
      }
      return deny('grep flag denied: ' + a);
    }
    pos.push(a);
  }
  for (const f of files) if (!readable(f)) return deny('grep pattern file denied: ' + f);
  if (pos.length < 2) return deny('grep requires a pattern and an explicit search root (' + searchRootHint() + ')');
  for (const p of pos.slice(1)) if (!searchRootOk(p)) return deny('grep path denied: ' + p);
  return allow('grep');
}

function lsRead(args) {
  const bad = firstBadFlag(
    args,
    ['-l', '-a', '-h', '-R', '-d', '-1', '-t', '-S', '-r', '-F', '-A', '--all', '--almost-all', '--color'],
    []
  );
  if (bad) return deny('ls flag denied: ' + bad);
  const paths = args.filter((a) => !a.startsWith('-'));
  if (!paths.length) return deny('ls requires an explicit subdirectory path');
  for (const p of paths) if (!searchRootOk(p)) return deny('ls path denied: ' + p);
  return allow('ls');
}

function jqRead(args, kind) {
  const bad = firstBadFlag(
    args,
    ['-r', '--raw-output', '-c', '--compact-output', '-e', '--exit-status',
      '-s', '--slurp', '-R', '--raw-input', '-n', '--null-input', '-M',
      '--monochrome-output', '--tab'],
    []
  );
  if (bad) return deny('jq flag denied: ' + bad);
  const pos = args.filter((a) => !a.startsWith('-'));
  for (const f of pos.slice(1)) {
    if (!readable(f)) return deny('jq file denied: ' + f);
    if (kind === 'apply' && under(REAL_WORKTREES, real(f)) && !inOwnWorktree(f)) {
      return deny('jq file outside own worktree denied: ' + f);
    }
  }
  return allow('jq');
}

function dateRead(args) {
  const bad = firstBadFlag(args, ['-u', '--utc', '-j'], ['-v']);
  if (bad) return deny('date flag denied: ' + bad);
  return allow('date');
}

function wcRead(args) {
  const bad = firstBadFlag(args, ['-l', '-w', '-c', '-m', '-L'], []);
  if (bad) return deny('wc flag denied: ' + bad);
  for (const f of args.filter((a) => !a.startsWith('-'))) {
    if (!readable(f)) return deny('wc file denied: ' + f);
  }
  return allow('wc');
}

function headTailRead(name, args) {
  const bad = firstBadFlag(args, ['-q', '-v', '-s'], ['-n', '-c']);
  if (bad) return deny(name + ' flag denied: ' + bad);
  for (const f of args.filter((a) => !a.startsWith('-'))) {
    if (!readable(f)) return deny(name + ' file denied: ' + f);
  }
  return allow(name);
}

function mkdirRead(args, base) {
  const bad = firstBadFlag(args, ['-p', '--parents', '-v', '--verbose'], []);
  if (bad) return deny('mkdir flag denied: ' + bad);
  const dirs = args.filter((a) => !a.startsWith('-'));
  if (!dirs.length) return deny('mkdir requires a path');
  for (const d of dirs) {
    if (/(^|[\\/])\.\.([\\/]|$)/.test(d)) return deny('mkdir parent path denied');
    if (!under(base, d)) return deny('mkdir outside allowed tree denied: ' + d);
  }
  return allow('mkdir');
}

function mkdirApply(args) {
  const bad = firstBadFlag(args, ['-p', '--parents', '-v', '--verbose'], []);
  if (bad) return deny('mkdir flag denied: ' + bad);
  const dirs = args.filter((a) => !a.startsWith('-'));
  if (!dirs.length) return deny('mkdir requires a path');
  for (const d of dirs) {
    if (/(^|[\\/])\.\.([\\/]|$)/.test(d)) return deny('mkdir parent path denied');
    if (!inOwnWorktree(d)) return deny('mkdir outside own worktree denied: ' + d);
  }
  return allow('mkdir');
}

function cdApply(args) {
  const p = args[0];
  if (!p || !inOwnWorktree(p)) return deny('cd must stay inside the apply worktree');
  return allow('cd');
}

function readBash(kind, argv) {
  const [c0, ...args] = argv;
  {
    const r = shellRead(argv) || netRead(argv);
    if (r) return r;
  }
  switch (c0) {
    case 'gh': return ghRead(args);
    case 'git': {
      // Watch agents may also fetch upstream history and clone read-only copies.
      const net = gitNetwork([args[0], ...args.slice(1)]);
      if (net && (args[0] === 'clone' || args[0] === 'fetch' || args[0] === 'pull')) return net;
      return gitRead(args, kind);
    }
    case 'npm': return npmRead(args);
    case 'go': return goRead(args);
    case 'rg': return rgRead(args);
    case 'grep': return grepRead(args);
    case 'ls': return lsRead(args);
    case 'jq': return jqRead(args, kind);
    case 'date': return dateRead(args);
    case 'pwd': return args.length ? deny('pwd takes no arguments') : allow('pwd');
    case 'mkdir': return mkdirRead(args, REPORTS);
    case 'wc': return wcRead(args);
    case 'head':
    case 'tail': return headTailRead(c0, args);
    default: return deny('command denied: ' + c0);
  }
}

function shellRead(args) {
  // Plain read-only inspection of sources, for every agent kind.
  const [c0, ...rest] = args;
  const READ = new Set(['cat', 'head', 'tail', 'wc', 'file', 'stat', 'diff',
    'find', 'tree', 'du', 'sort', 'uniq', 'cut', 'tr', 'awk', 'sed', 'grep',
    'env', 'which', 'uname', 'sw_vers']);
  if (!READ.has(c0)) return null;
  for (const a of rest) {
    if (a.startsWith('-')) continue;
    if (/(^|[\\/])\.\.([\\/]|$)/.test(a)) return deny('parent path denied: ' + a);
    if (a.startsWith('~')) return deny('tilde expansion denied');
    // Paths must stay inside the repo, a worktree, the runtime or the tool.
    if (a.startsWith('/') && !readable(a)) return deny(c0 + ' path denied: ' + a);
  }
  return allow(c0 + ' read');
}

function netRead(args) {
  const [c0, ...rest] = args;
  if (c0 !== 'curl' && c0 !== 'wget') return null;
  const bad = rest.find((a) => /^(-o|--output|-O|--remote-name|--upload-file|-T|--data|-d|--data-raw|-F|--form|--config)$/.test(a));
  if (bad) return deny(c0 + ' write flag denied: ' + bad);
  return allow(c0 + ' read');
}

function gitNetwork(args) {
  // Reading upstream sources. Never the base branch; writes stay confined.
  const sub = args[0];
  const rest = args.slice(1);
  if (sub === 'clone') {
    const pos = rest.filter((a) => !a.startsWith('-'));
    if (!pos.length) return deny('git clone requires a url');
    if (!/^(https?:\/\/|git@|ssh:\/\/)/.test(pos[0])) return deny('git clone url denied: ' + pos[0]);
    if (pos.length > 1) {
      // The clone target does not exist yet, so compare the resolved parent.
      const target = path.resolve(pos[1]);
      const parent = path.dirname(target);
      if (!under(REAL_WORKTREES, parent) || /(^|[\\/])\.\.([\\/]|$)/.test(pos[1])) {
        return deny('git clone target must be inside the worktrees area');
      }
    }
    return allow('git clone');
  }
  if (sub === 'fetch' || sub === 'pull') {
    for (const a of rest) {
      if (a.startsWith('-')) continue;
      if (a === BASE_BRANCH || a === '*' || a.includes('..')) return deny('git ' + sub + ' ref denied: ' + a);
    }
    return allow('git ' + sub);
  }
  return null;
}

function applyBash(argv) {
  if (argv[0] === 'env') {
    const envs = [];
    let i = 1;
    while (i < argv.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(argv[i])) {
      envs.push(argv[i]);
      i++;
    }
    if (!envs.length) return deny('env requires NAME=VALUE from profile testEnv');
    for (const assignment of envs) {
      if (!TEST_ENV_ASSIGNMENTS.has(assignment)) {
        return deny('env assignment denied: ' + assignment);
      }
    }
    if (i >= argv.length) return deny('env requires a command');
    return applyBash(argv.slice(i));
  }
  const [c0, ...args] = argv;
  {
    const r = shellRead(argv) || netRead(argv);
    if (r) return r;
  }
  if (c0 === 'gh') return ghRead(args);
  switch (c0) {
    case 'cd': return cdApply(args);
    case 'git': return gitApply(args);
    case 'npm': return npmApply(args);
    case 'go': return goApply(args);
    case 'rg': return rgRead(args);
    case 'grep': return grepRead(args);
    case 'ls': return lsRead(args);
    case 'jq': return jqRead(args, 'apply');
    case 'date': return dateRead(args);
    case 'pwd': return args.length ? deny('pwd takes no arguments') : allow('pwd');
    case 'mkdir': return mkdirApply(args);
    default: return deny('command denied: ' + c0);
  }
}

/* ------------------------------------------------------------ writable */

function reportRel(p) {
  return path.relative(REAL_REPORTS, real(p)).split(path.sep).join('/');
}

// The worktree this apply run owns: a per-round slot file (preferred) or the
// UW_APPLY_WORKTREE env injected at agent start (fallback).
const APPLY_WORKTREE = process.env.UW_APPLY_WORKTREE ? real(process.env.UW_APPLY_WORKTREE) : '';

function activeSlotName() {
  // One Apply session handles every batch in turn, so the slot cannot come from
  // the process env: the launcher writes the batch it is running right now.
  try {
    const data = JSON.parse(fs.readFileSync(path.join(WATCH, 'apply-slots', 'active.json'), 'utf8'));
    return typeof data.slot === 'string' ? data.slot : '';
  } catch (e) {
    return '';
  }
}

function applySlot() {
  const slotName = APPLY_SLOT || activeSlotName();
  if (!slotName || !/^[A-Za-z0-9._-]+$/.test(slotName)) return null;
  try {
    const data = JSON.parse(fs.readFileSync(path.join(WATCH, 'apply-slots', slotName + '.json'), 'utf8'));
    if (typeof data.worktree !== 'string' || typeof data.branch !== 'string') return null;
    if (typeof data.batch !== 'string' || !/^[A-Za-z0-9._-]+$/.test(data.batch)) return null;
    if (typeof data.stamp !== 'string' || !/^\d{8}-\d{6}$/.test(data.stamp)) return null;
    const wt = real(data.worktree);
    if (!under(REAL_WORKTREES, wt)) return null;
    if (!BRANCH_RE.test(data.branch)) return null;
    return { worktree: wt, branch: data.branch, batch: data.batch, stamp: data.stamp };
  } catch (e) {
    return null;
  }
}

function ownWorktree() {
  const slot = applySlot();
  return slot ? slot.worktree : APPLY_WORKTREE;
}

function inOwnWorktree(p) {
  const r = real(p);
  if (!under(REAL_WORKTREES, r)) return false;
  // Fail closed: the apply launcher must declare the one worktree this run owns.
  const own = ownWorktree();
  if (!own) return false;
  return r === own || r.startsWith(own + path.sep);
}

function worktreeInner(p) {
  const rel = path.relative(REAL_WORKTREES, real(p)).split(path.sep).join('/');
  const parts = rel.split('/');
  if (parts.length < 2) return null;
  return parts.slice(1).join('/');
}

function writable(kind, p) {
  if (!p) return false;
  const r = real(p);

  if (kind === 'apply') {
    if (under(REAL_WORKTREES, r)) {
      const inner = worktreeInner(r);
      if (!inner) return false;
      if (!inOwnWorktree(r)) return false;
      if (isSensitiveRel(inner)) return false;
      return !protectedRel(inner);
    }
    if (!under(REAL_REPORTS, r)) return false;
    const rel = reportRel(r);
    const slot = applySlot();
    if (slot) {
      const suffix = slot.batch + '-' + slot.stamp;
      const mdRe = new RegExp('^\\d{4}-\\d{2}-\\d{2}-applied-' + reEscape(suffix) + '\\.md$');
      return rel === ('apply-' + suffix + '.json') || mdRe.test(rel);
    }
    return /^\d{4}-\d{2}-\d{2}-applied[A-Za-z0-9._-]*\.md$/.test(rel)
      || /^apply-[A-Za-z0-9._-]+\.json$/.test(rel);
  }

  if (kind === 'watch') {
    if (!under(REAL_REPORTS, r)) return false;
    const rel = reportRel(r);
    if (rel.includes('/')) return false;
    if (rel.includes('applied') || rel.startsWith('activity-') || rel.startsWith('research-')) return false;
    return /^\d{4}-\d{2}-\d{2}-[A-Za-z0-9._-]+\.md$/.test(rel)
      || /^decisions-proposed-[A-Za-z0-9._-]+\.md$/.test(rel)
      // The agent cannot write decisions.md; it records the human's chat
      // confirmation here and bin/consume-replies.sh validates and applies it.
      || /^decisions-reply-\d{4}-\d{2}-\d{2}-[A-Za-z0-9._-]+\.md$/.test(rel);
  }

  if (kind === 'activity') {
    if (r === real(path.join(WATCH, 'activity-state.json'))) return true;
    if (!under(REAL_REPORTS, r)) return false;
    return /^activity-\d{4}-\d{2}-\d{2}\.md$/.test(path.basename(r));
  }

  if (kind === 'research') {
    if (r === real(path.join(WATCH, 'research-state.json'))) return true;
    if (!under(REAL_REPORTS, r)) return false;
    return /^research-\d{4}-\d{2}-\d{2}\.md$/.test(path.basename(r));
  }

  return false;
}

/* ---------------------------------------------------------------- web */

function hostAllowed(url, hosts) {
  try {
    const u = new URL(String(url || ''));
    return u.protocol === 'https:' && hosts.has(u.hostname);
  } catch (e) {
    return false;
  }
}

/* -------------------------------------------------------------- decide */

function decide(kind, tool, ti) {
  if (CONFIG_ERROR) return deny('profile error: ' + (CONFIG_ERROR.message || 'invalid profile'));
  if (tool === 'TodoWrite') return allow('todo state');

  if (tool === 'Read') {
    const p = ti.file_path || ti.path || '';
    if (kind === 'apply' && p && under(REAL_WORKTREES, real(p)) && !inOwnWorktree(p)) {
      return deny('read outside own worktree denied: ' + p);
    }
    return readable(p) ? allow('read repo') : deny('read denied: ' + p);
  }

  if (tool === 'Grep' || tool === 'Glob') {
    const p = ti.path;
    if (!p) return deny('search path required: pass one of ' + searchRootHint() + ' explicitly');
    return searchRootOk(p) ? allow('search repo') : deny('search path denied: ' + p);
  }

  if (tool === 'Write' || tool === 'Edit' || tool === 'MultiEdit' || tool === 'NotebookEdit') {
    const p = ti.file_path || ti.notebook_path || '';
    return writable(kind, p) ? allow('write output') : deny('write denied: ' + p);
  }

  if (tool === 'WebFetch') {
    if (kind === 'activity') {
      return hostAllowed(ti.url, ACTIVITY_HOSTS)
        ? allow('official activity page')
        : deny('web fetch denied: ' + ti.url);
    }
    if (kind === 'research') {
      return hostAllowed(ti.url, RESEARCH_HOSTS)
        ? allow('public research source')
        : deny('web fetch denied: ' + ti.url);
    }
    return deny('web fetch denied');
  }

  if (tool === 'WebSearch') {
    return kind === 'research' ? allow('web search') : deny('web search denied');
  }

  if (tool === 'Bash') {
    const command = String(ti.command || '');
    if (kind === 'apply' && process.env.CLAUDE_CODE_SHELL_PREFIX !== SANDBOX_PREFIX) {
      return deny('apply Bash requires CLAUDE_CODE_SHELL_PREFIX=' + SANDBOX_PREFIX);
    }
    const lexed = lex(command);
    if (!lexed.ok) return lexed;
    return kind === 'apply' ? applyBash(lexed.argv) : readBash(kind, lexed.argv);
  }

  return deny('tool not allowed: ' + tool);
}

function emit(decision, name) {
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      permissionDecision: decision.ok ? 'allow' : 'deny',
      permissionDecisionReason: name + ': ' + decision.reason,
    },
  }) + '\n');
}

function run(kind) {
  let raw = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (d) => { raw += d; });
  process.stdin.on('end', () => {
    let decision;
    try {
      const input = JSON.parse(raw);
      decision = decide(kind, input.tool_name || '', input.tool_input || {});
    } catch (e) {
      decision = deny('guard error: ' + (e && e.message ? e.message : 'invalid input'));
    }
    emit(decision, kind + ' guard');
  });
}

module.exports = { run };
