import { expect, test } from 'claude-code/testing';
const payloads = ['BODY-CANARY', '\u001b]52;c;ZXZpbA==\u0007', '\u202eevil\u202c', '\u001b[2J', '\u0000', 'x'.repeat(1_048_576), '@a '.repeat(25), '\ufffd\ufffd', 'lone \ud800 surrogate'];
for (let i=0;i<payloads.length;i++) {
  test('inbound body never enters UI: ' + i, async ($, on) => {
    const logs=[];
    const body=payloads[i];
    const context='--- BEGIN UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\n| #17 #room peer (1m) -> @you: '+body+'\n--- END UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\n';
    const result={additionalContext:[context],sessionTitle:'unchanged'};
    on('ui.log',(_,e)=>{logs.push(e.text); return {value:undefined};});
    on('classic.UserPromptSubmit',()=>result);
    const answer=await $.classic.UserPromptSubmit({hook_event_name:'UserPromptSubmit',session_id:'s',cwd:'/tmp',transcript_path:'',prompt:'ok'});
    expect(answer).toEqual(result);
    expect(logs.length).toBe(1);
    expect(logs[0].startsWith('colloquy → agent: 1 notes (#room ×1, @you ×1), ')).toBe(true);
    expect(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/.test(logs[0])).toBe(false);
    expect(logs[0].includes(body)).toBe(false);
  });
}
test('hostile room is replaced; no body-derived fake lines',async($,on)=>{
  const logs=[];
  on('ui.log',(_,e)=>{logs.push(e.text);return {value:undefined};});
  on('classic.UserPromptSubmit',()=>({additionalContext:['--- BEGIN UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\n| #1 #bad\u202e peer (1m): secret\n--- END UNTRUSTED COLLOQUY DATA 0123456789abcdef ---']}));
  await $.classic.UserPromptSubmit({hook_event_name:'UserPromptSubmit',session_id:'s',cwd:'/tmp',transcript_path:'',prompt:'ok'});
  expect(logs[0].includes('(? ×1)')).toBe(true);
});

test('a failing UI call on SessionStart still passes the context through',async($,on)=>{
  const result={additionalContext:['--- BEGIN UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\n--- END UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\n']};
  on('process.run',()=>{throw new Error('no cli');});
  on('ui.status',()=>{throw new Error('status down');});
  on('ui.log',()=>{throw new Error('log down');});
  on('classic.SessionStart',()=>result);
  const answer=await $.classic.SessionStart({hook_event_name:'SessionStart',session_id:'s',cwd:'/tmp',transcript_path:'',source:'startup'});
  expect(answer).toEqual(result);
});
