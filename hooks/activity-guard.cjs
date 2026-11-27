#!/usr/bin/env node
'use strict';

// PreToolUse guard for the Arknights activity watch agent.
// Policy lives in hooks/lib/guard-core.cjs.

require('./lib/guard-core.cjs').run('activity');
