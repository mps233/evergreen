#!/usr/bin/env node
'use strict';

// PreToolUse guard for the read-only evergreen agents.
// Policy lives in hooks/lib/guard-core.cjs.

require('./lib/guard-core.cjs').run('watch');
