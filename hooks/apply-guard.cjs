#!/usr/bin/env node
'use strict';

// PreToolUse guard for the upstream-watch APPLY agent.
// Policy lives in hooks/lib/guard-core.cjs: worktree-only writes, strict git/npm/go argv.

require('./lib/guard-core.cjs').run('apply');
