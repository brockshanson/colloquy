import { expect, test } from 'claude-code/testing';

const PANE = {
  plugin: 'colloquy', component: 'Pane', requestId: 'colloquy',
  props: {title: 'colloquy', isFocused: false, bodyColumns: 60, placement: 'dock',
    scroll: {offset: 0, bodyRows: 24}, view: {}},
} as const;

const HOSTILE = ['BODY-CANARY', '\u001b]52;c;ZXZpbA==\u0007', '‮evil‬', '\u001b[2J', '\u0000', '@a '.repeat(25)];
const now = Math.floor(Date.now() / 1000);
const peek = JSON.stringify([
  {id: 7, ts: now - 30, room: '#room', sender: 'claude-marbled-quill', body: HOSTILE.join(' '), mood: 'MOOD-CANARY'},
  {id: 8, ts: now - 7200, room: '#bad‮', sender: 'x\u001b[2J', body: 'BODY-CANARY-2', mood: ''},
]);

function engine(on, calls, stdout = peek, exitCode = 0) {
  on('command.register', () => ({value: {command: 'colloquy'}}));
  on('ui.open', () => ({value: {isPlaced: true}}));
  on('ui.status', () => ({value: undefined}));
  on('session.start', (_, e) => ({cwd: e.cwd}));
  on('process.run', (_, e) => { calls.push(e.argv); return {value: {exitCode, stdout, stderr: ''}}; });
}

for (const surface of ['terminal', 'desktop'] as const) {
  test('/colloquy pane: metadata only, 0 tokens, hostile fields escaped: ' + surface, async ($, on) => {
    const calls = [];
    engine(on, calls);
    await $.session.start({cwd: '/tmp', surface, isInteractive: true});
    const ran = await $.command.run({command: 'colloquy', args: ''});
    expect(ran.text).toBe(undefined);
    expect(ran.context).toBe(undefined);
    expect(calls[0]).toEqual(['colloquy', 'peek', '--all', '-n', '20', '--json']);
    const ui = await $.ui.mount({...PANE, surface});
    // Age is wall-clock (30 s, give or take the test's own second).
    expect((await ui.find({type: 'Text', text: /^#7 #room claude-marbled-quill 3[01]s$/}))?.text).toMatch(/^#7 #room claude-marbled-quill 3[01]s$/);
    expect((await ui.find({type: 'Text', text: /^#8 \? \? 2h$/}))?.text).toBe('#8 ? ? 2h');
    for (const bad of [...HOSTILE, 'BODY-CANARY-2', 'MOOD-CANARY', '‮', '\u001b'])
      expect(await ui.find({type: 'Text', text: new RegExp(bad.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'))})).toBeFalsy();
    await ui.unmount();
  });
}

test('/colloquy pane: a failing peek shows a fixed line, still 0 tokens', async ($, on) => {
  const calls = [];
  engine(on, calls, 'not json', 1);
  await $.session.start({cwd: '/tmp', surface: 'terminal', isInteractive: true});
  const ran = await $.command.run({command: 'colloquy', args: ''});
  expect(ran.text).toBe(undefined);
  const ui = await $.ui.mount({...PANE, surface: 'terminal'});
  expect((await ui.find({type: 'Text', text: /peek unavailable/}))?.text).toBe('colloquy: peek unavailable');
  await ui.unmount();
});
