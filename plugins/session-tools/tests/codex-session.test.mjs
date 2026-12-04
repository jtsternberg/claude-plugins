import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const cli = path.resolve('plugins/session-tools/scripts/export-session.mjs');
test('finds and digests a Codex rollout by ID without dropping the conversation', t => {
 const home = fs.mkdtempSync(path.join(os.tmpdir(), 'session-codex-'));
 t.after(() => fs.rmSync(home, { recursive: true, force: true }));
 const id = '01a23c11-ac71-7c42-ae16-657061732bd7';
 const dir = path.join(home, '.codex', 'sessions', '2026', '12', '03');
 fs.mkdirSync(dir, { recursive: true });
 const records = [
  {type:'session_meta',timestamp:'2026-12-03T12:00:00Z',payload:{id,cwd:'/tmp/project'}},
  {type:'response_item',timestamp:'2026-12-03T12:01:00Z',payload:{type:'message',role:'user',content:[{type:'input_text',text:'Investigate the missing session'}]}},
  {type:'response_item',timestamp:'2026-12-03T12:02:00Z',payload:{type:'message',role:'assistant',phase:'final_answer',content:[{type:'output_text',text:'Found the cause.'}]}},
 ];
 fs.writeFileSync(path.join(dir, `rollout-2026-12-03T12-00-00-${id}.jsonl`), records.map(JSON.stringify).join('\n')+'\n');
 const result = spawnSync(process.execPath,[cli,id,'--format','digest','--no-judge','--no-beads'], {encoding:'utf8',env:{...process.env,HOME:home,CODEX_HOME:path.join(home,'.codex'),CODEX_SESSIONS_DIR:path.join(home,'.codex','sessions'),CLAUDE_CONFIG_DIR:path.join(home,'.claude')}});
 assert.equal(result.status,0,result.stderr);
 assert.match(result.stdout,/Investigate the missing session/);
 assert.match(result.stdout,/Found the cause/);
 assert.match(result.stdout,/\*\*Codex:\*\*/);
 assert.match(result.stdout,/tool calls and outputs are omitted/);
 assert.match(result.stdout,/\*\*UNKNOWN\*\*/);
 assert.match(result.stdout,/\/tmp\/project/);
 const prefix = spawnSync(process.execPath,[cli,id.slice(0,8),'--format','json','--no-judge','--no-beads'], {encoding:'utf8',env:{...process.env,HOME:home,CODEX_HOME:path.join(home,'.codex'),CODEX_SESSIONS_DIR:dir,CLAUDE_CONFIG_DIR:path.join(home,'.claude'),AGENT_CLAUDE_CONFIG_DIRS:''}});
 assert.equal(prefix.status,0,prefix.stderr);
 assert.equal(JSON.parse(prefix.stdout).meta.sessionId,id);
});

test('duplicate exact IDs across harnesses are reported as ambiguous', t => {
 const home = fs.mkdtempSync(path.join(os.tmpdir(), 'session-dup-'));
 t.after(() => fs.rmSync(home, { recursive: true, force: true }));
 const id = '01a23c11-ac71-7c42-ae16-657061732bd7';
 const codex = path.join(home,'codex','sessions','2026','12','03');
 const claude = path.join(home,'claude','projects','project');
 for (const d of [codex,claude]) fs.mkdirSync(d,{recursive:true});
 fs.writeFileSync(path.join(codex,`rollout-2026-12-03T12-00-00-${id}.jsonl`),JSON.stringify({type:'session_meta',payload:{id}})+'\n');
 fs.writeFileSync(path.join(claude,`${id}.jsonl`),JSON.stringify({type:'user',sessionId:id,message:{content:'hello'}})+'\n');
 const result = spawnSync(process.execPath,[cli,id,'--no-judge','--no-beads'],{encoding:'utf8',env:{...process.env,HOME:home,CODEX_HOME:path.join(home,'codex'),CODEX_SESSIONS_DIR:path.join(home,'codex','sessions'),CLAUDE_CONFIG_DIR:path.join(home,'claude'),AGENT_CLAUDE_CONFIG_DIRS:''}});
 assert.notEqual(result.status,0);
 assert.match(result.stderr,/ambiguous/i);
});
