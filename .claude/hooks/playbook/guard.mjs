#!/usr/bin/env node
// PreToolUse guard: an edit to a guarded path (generated graph, .env*, lockfiles) asks the user first.
// "ask", never "deny": the user can approve the edit in the prompt.
import { isAbsolute } from 'node:path';
import { loadConfig, matches, projectDir, readStdin, rel } from './lib.mjs';

const input = readStdin();
const root = projectDir();
const cfg = loadConfig(root);
const file = input.tool_input?.file_path || input.tool_input?.notebook_path;
if (!cfg || !file) process.exit(0);

const path = isAbsolute(file) ? rel(root, file) : file;
if (path.startsWith('..') || !matches(path, cfg.guards)) process.exit(0);

console.log(JSON.stringify({
  hookSpecificOutput: {
    hookEventName: 'PreToolUse',
    permissionDecision: 'ask',
    permissionDecisionReason: `playbook guard: ${path} is guarded (generated, secret or lockfile). Approve only if you meant to edit it by hand.`,
  },
}));
