#!/usr/bin/env node
// SessionStart + SubagentStart: the main session and every dispatched agent start with the playbook index
// in context. A CLAUDE.md pointer alone gets grepped, not read; Explore and Plan skip CLAUDE.md entirely.
import { existsSync, readFileSync } from 'node:fs';
import { join, posix } from 'node:path';
import { loadConfig, projectDir, readStdin } from './lib.mjs';

const input = readStdin();
const root = projectDir();
const cfg = loadConfig(root);
if (!cfg) process.exit(0);

const indexPath = posix.join(posix.dirname(cfg.unmappedDoc), 'index.md');
if (!existsSync(join(root, indexPath))) process.exit(0);
const index = readFileSync(join(root, indexPath), 'utf8').slice(0, 6000);

console.log(JSON.stringify({
  hookSpecificOutput: {
    hookEventName: input.hook_event_name === 'SessionStart' ? 'SessionStart' : 'SubagentStart',
    additionalContext:
      `This repo has an agent playbook. Read it before searching: it says where each area lives, what changes together, and the known pitfalls. Paths below are relative to ${posix.dirname(indexPath)}/.\n\n${index}`,
  },
}));
