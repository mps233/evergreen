#!/usr/bin/env node
'use strict';

// PreToolUse guard for the daily tech research scout.
// Policy lives in hooks/lib/guard-core.cjs.

require('./lib/guard-core.cjs').run('research');
