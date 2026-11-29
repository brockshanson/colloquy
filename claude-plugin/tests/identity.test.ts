import { expect, mock, test } from 'claude-code/testing';

test('classic identity is validated, stored by session, and shown', async ($, on) => {
  const statuses = []; const calls = [];
  mock.store(on);
  on('process.run', (_, e) => { calls.push(e); return {value:{exitCode:0, stdout:'claude-plush-awl\n', stderr:''}}; });
  on('ui.status', (_, e) => { statuses.push(e.text); return {value:undefined}; });
  on('ui.log', () => ({value:undefined}));
  on('classic.SessionStart', () => ({}));
  await $.classic.SessionStart({hook_event_name:'SessionStart', session_id:'lens-test', source:'startup', cwd:'/tmp', transcript_path:''});
  expect(statuses).toEqual(['colloquy · claude-plush-awl']);
  expect(calls[0].argv).toEqual(['colloquy','coin','--prefix','claude','lens-test']);
  await $.classic.SessionStart({hook_event_name:'SessionStart', session_id:'lens-test', source:'compact', cwd:'/tmp', transcript_path:''});
  expect(calls.length).toBe(1);
});

for (const value of ['bad\u001b[2J', 'good\nother', 'x'.repeat(200)]) {
  test('hostile coin output is hidden: ' + value.length, async ($, on) => {
    const statuses = []; const logs = [];
    mock.store(on);
    on('process.run', () => ({value:{exitCode:0, stdout:value, stderr:''}}));
    on('ui.status', (_, e) => { statuses.push(e.text); return {value:undefined}; });
    on('ui.log', (_, e) => { logs.push(e.text); return {value:undefined}; });
    on('classic.SessionStart', () => ({}));
    await $.classic.SessionStart({hook_event_name:'SessionStart',session_id:'hostile',source:'startup',cwd:'/tmp',transcript_path:''});
    expect(statuses).toEqual([undefined]);
    expect(logs).toEqual(['colloquy: identity unavailable', 'colloquy → agent: quiet']);
  });
}

for (const same of [true,false]) {
  test('cached identity is bound to coin configuration: '+same,async($,on)=>{
    const statuses=[];let runs=0;
    mock.store(on,{'identity:cache-test':{handle:'cached-handle',cli:'colloquy',prefix:same?'claude':'other'}});
    on('process.run',()=>{runs++;return {value:{exitCode:0,stdout:'claude-plush-awl\n',stderr:''}};});
    on('ui.status',(_,e)=>{statuses.push(e.text);return {value:undefined};});
    on('ui.log',()=>({value:undefined}));
    on('classic.SessionStart',()=>({}));
    await $.classic.SessionStart({hook_event_name:'SessionStart',session_id:'cache-test',source:'resume',cwd:'/tmp',transcript_path:''});
    expect(runs).toBe(same?0:1);
    expect(statuses).toEqual([same?'colloquy · cached-handle':'colloquy · claude-plush-awl']);
  });
}
