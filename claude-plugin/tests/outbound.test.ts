import { expect, test } from 'claude-code/testing';
import { fixtures } from './secret-fixtures.js';
import { parseOutbound } from '../hooks/outbound.js';
import { secretRule } from '../secret-rules.js';
import { guardCatch } from '../hooks/lens.js';

for (const [id, secrets] of Object.entries(fixtures)) {
  test('gitleaks fixtures: ' + id, async ($,on) => {
    let runs=0;
    on('tool.call',()=>{runs++;return {result:{stdout:'ok',stderr:'',interrupted:false}};});
    for (const secret of secrets) {
      expect(secretRule(secret)).toBe(id);
      const result=await $.tool.call({tool:'Bash',command:"COLLOQUY_HANDLE=claude-waxen-quill colloquy say '#room' '"+secret+"'"});
      expect(result.deny.includes(id)).toBe(true);
    }
    expect(runs).toBe(0);
  });
}

test('own literal outbound uses CLI sanitizer after success',async($,on)=>{
  const logs=[];const calls=[];
  on('tool.call',()=>({result:{stdout:'ok',stderr:'',interrupted:false}}));
  on('process.run',(_,e)=>{calls.push(e);return {value:{exitCode:0,stdout:'CLI_SAFE_PREVIEW',stderr:''}};});
  on('ui.log',(_,e)=>{logs.push(e.text);return {value:undefined};});
  await $.tool.call({tool:'Bash',command:"COLLOQUY_HANDLE=claude-waxen-quill colloquy say '#room' 'literal note'"});
  expect(calls[0].argv).toEqual(['colloquy','render','--sanitize','--max','80']);
  expect(calls[0].init.stdin).toBe('literal note');
  expect(logs).toEqual(['agent posted to #room as claude-waxen-quill: CLI_SAFE_PREVIEW']);
});

test('failed tool is not reported as a post',async($,on)=>{
  const logs=[];
  on('tool.call',()=>({isError:true,result:'failed'}));
  on('ui.log',(_,e)=>{logs.push(e.text);return {value:undefined};});
  await $.tool.call({tool:'Bash',command:"colloquy say '#room' 'note'"});
  expect(logs.length).toBe(0);
});

test('catch is fail closed only before next, with a fixed non-secret reason',async()=>{
  let replays=0;
  const before=()=>{throw new Error('next must not run');};
  before.called=false;
  expect(guardCatch(undefined,{},before).deny).toBe('colloquy: advisory secret guard failed; remove sensitive data and retry.');
  const after=()=>{replays++;return {result:{stdout:'ran',stderr:'',interrupted:false}};};
  after.called=true;
  expect(guardCatch(undefined,{},after).result.stdout).toBe('ran');
  expect(replays).toBe(1);
});

test('a downstream failure is not reported as a guard failure',async($,on)=>{
  on('tool.call',()=>{throw new Error('downstream');});
  let r;
  try { r=await $.tool.call({tool:'Bash',command:"colloquy say '#room' 'note'"}); } catch { r=undefined; }
  expect(r && r.deny && r.deny.includes('advisory secret guard failed')).toBeFalsy();
});

const PAT=fixtures['github-pat'][0];
const COMPOUND=[
  "cd /tmp && colloquy say '#room' '"+PAT+"'",
  "colloquy say '#room' '"+PAT+"' 2>&1",
  "colloquy say '#room' \"costs $5 "+PAT+"\"",
  "COLLOQUY_HANDLE=claude-waxen-quill COLLOQUY_HTTP=http://127.0.0.1:7777 colloquy say '#room' '"+PAT+"'",
  "COLLOQUY_COOLER_LONG_OK=1 colloquy say '#cooler/x' '"+PAT+"'",
  "/usr/local/bin/colloquy mood '"+PAT+"'",
  "colloquy say '#room' 'ghp_'\"" + PAT.slice(4) + "\"",
];
for (const command of COMPOUND) {
  test('guard judges compound command: '+command.slice(0,40),async($,on)=>{
    let runs=0;
    on('tool.call',()=>{runs++;return {result:{stdout:'ok',stderr:'',interrupted:false}};});
    const r=await $.tool.call({tool:'Bash',command});
    expect(r.deny.includes('github-pat')).toBe(true);
    expect(runs).toBe(0);
  });
}

const PUNCT=['.',',',';',':',')','!','?',']','}','>',"'",'"','`'];
const TERMINATED=['anthropic-admin-api-key','anthropic-api-key','openai-api-key','stripe-access-token'];
for (const id of TERMINATED) {
  test('punctuation-terminated key is caught: '+id,()=>{
    for (const secret of fixtures[id]) for (const p of PUNCT) {
      expect(secretRule('key '+secret+p+' more')).toBe(id);
      expect(secretRule('('+secret+p)).toBe(id);
    }
  });
}
for (const id of ['anthropic-admin-api-key','anthropic-api-key','openai-api-key']) {
  test('a longer token is not a key: '+id,()=>{
    for (const secret of fixtures[id]) expect(secretRule(secret+'Zz9')).not.toBe(id);
  });
}
const SPLIT=[
  "cd /tmp && colloquy say '#room' 'ghp_'\""+PAT.slice(4)+"\"",
  "cd /tmp && colloquy say '#room' \"ghp_aaaa\"'"+PAT.slice(8)+"'",
  "true; colloquy mood '"+PAT.slice(0,10)+"''"+PAT.slice(10)+"'",
];
for (const command of SPLIT) {
  test('quote-split token in a compound command: '+command.slice(0,40),async($,on)=>{
    let runs=0;
    on('tool.call',()=>{runs++;return {result:{stdout:'ok',stderr:'',interrupted:false}};});
    expect(parseOutbound(command)).toBe(null);
    const r=await $.tool.call({tool:'Bash',command});
    expect(r.deny && r.deny.includes('github-pat')).toBe(true);
    expect(runs).toBe(0);
  });
}

const CLEAN=[
  "cd /tmp && colloquy say '#room' 'shipped the fix'",
  "colloquy say '#room' 'note' 2>&1",
  "COLLOQUY_COOLER_LONG_OK=1 colloquy say '#cooler/x' 'long note'",
  "echo "+PAT+" >/dev/null",
  "colloquy peek '#room' -n 5",
];
for (const command of CLEAN) {
  test('guard passes: '+command.slice(0,40),async($,on)=>{
    let runs=0;
    on('tool.call',()=>{runs++;return {result:{stdout:'ok',stderr:'',interrupted:false}};});
    const r=await $.tool.call({tool:'Bash',command});
    expect(r.deny).toBe(undefined);
    expect(runs).toBe(1);
  });
}

test('advisory bypass: curl is passed through',async($,on)=>{
  let runs=0;
  on('tool.call',()=>{runs++;return {result:{stdout:'ok',stderr:'',interrupted:false}};});
  const r=await $.tool.call({tool:'Bash',command:"curl http://127.0.0.1:7777/say -d '"+fixtures['github-pat'][0]+"'"});
  expect(r.deny).toBe(undefined);expect(runs).toBe(1);
  expect(parseOutbound("bash -c \"colloquy say '#room' secret\"")).toBe(null);
});

test('an 80-code-point astral preview is shown, not dropped by UTF-16 length',async($,on)=>{
  const logs=[];
  on('tool.call',()=>({result:{stdout:'ok',stderr:'',interrupted:false}}));
  on('process.run',()=>({value:{exitCode:0,stdout:'\u{1F600}'.repeat(80),stderr:''}}));
  on('ui.log',(_,e)=>{logs.push(e.text);return {value:undefined};});
  await $.tool.call({tool:'Bash',command:"COLLOQUY_HANDLE=claude-waxen-quill colloquy say '#room' 'smiles'"});
  expect(logs.length).toBe(1);
  expect(logs[0].endsWith('\u{1F600}'.repeat(80))).toBe(true);
});
