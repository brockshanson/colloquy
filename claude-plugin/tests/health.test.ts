import { expect, mock, test } from 'claude-code/testing';

for (const mode of ['healthy', 'down', 'flap', 'hang']) {
  test('health: ' + mode, async ($, on) => {
    const clock = mock.clock(on);
    const statuses = []; const toasts = []; const logs = []; const calls = [];
    let n = 0;
    on('ui.status', (_, e) => { statuses.push(e.text); return {value:undefined}; });
    on('ui.toast', (_, e) => { toasts.push({text:e.text, at:clock.now()}); return {value:undefined}; });
    on('ui.log', (_, e) => { logs.push(e.text); return {value:undefined}; });
    on('session.start', (_, e) => ({cwd:e.cwd}));
    on('process.run', async (_, e) => {
      calls.push(e); n++;
      expect(e.init.timeoutMs).toBe(2500);
      if (mode === 'hang') await clock.sleep(999_999);
      const down = mode === 'down' || (mode === 'flap' && n % 2 === 1);
      return {value:{exitCode:down ? 1 : 0,stdout:JSON.stringify({checks:[{name:'transport',status:'PASS'}]}),stderr:''}};
    });
    await $.session.start({surface:'terminal',isInteractive:true,cwd:'/tmp'});
    await clock.advance(60_000);
    if (mode === 'healthy') { expect(statuses).toEqual([]); expect(toasts).toEqual([]); }
    if (mode === 'down') {
      expect(statuses).toEqual(['⚠ colloquy: down; briefing off']);
      await clock.advance(60_000);
      expect(toasts.length).toBe(1);
    }
    if (mode === 'flap') {
      await clock.advance(1_200_000);
      expect(toasts.length).toBeGreaterThan(1);
      for (let i=1;i<toasts.length;i++) expect(toasts[i].at-toasts[i-1].at).toBeGreaterThanOrEqual(600_000);
      expect(logs.includes('colloquy: transport recovered')).toBe(true);
    }
    if (mode === 'hang') {
      await clock.advance(3000);
      expect(statuses).toEqual(['⚠ colloquy: down; briefing off']);
      await clock.advance(300_000);
      expect(calls.length).toBe(1);
    }
  });
}

test('health: a repeated session.start does not stack the poll',async($,on)=>{
  const clock=mock.clock(on); let calls=0;
  on('ui.status',()=>({value:undefined}));
  on('session.start',(_,e)=>({cwd:e.cwd}));
  on('process.run',()=>{calls++;return {value:{exitCode:0,stdout:JSON.stringify({checks:[{name:'transport',status:'PASS'}]}),stderr:''}};});
  await $.session.start({surface:'terminal',isInteractive:true,cwd:'/tmp'});
  await $.session.start({surface:'terminal',isInteractive:true,cwd:'/tmp'});
  await clock.advance(60_000);
  expect(calls).toBe(1);
});
