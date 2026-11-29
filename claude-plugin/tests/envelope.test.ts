import { expect, mock, test } from 'claude-code/testing';

const PANE = {
  plugin: 'colloquy', component: 'Pane', requestId: 'colloquy', surface: 'terminal',
  props: {title: 'colloquy', isFocused: false, bodyColumns: 60, placement: 'dock',
    scroll: {offset: 0, bodyRows: 24}, view: {}},
} as const;

const doctor = {schema_version: '1', overall: 'PASS', checks: [{name: 'transport', status: 'PASS'}]};
const now = Math.floor(Date.now() / 1000);
const rows = [{id: 7, ts: now - 7200, room: '#room', sender: 'claude-marbled-quill', body: 'BODY-CANARY', mood: ''}];
const err = (type: string) => ({error: type, exit: 1, input: 'http://127.0.0.1:7777/peek',
  suggestion: 'colloquy doctor', message: 'HTTP read failed (is colloquyd running?)'});

const SHAPES = {
  bare: (d: unknown) => JSON.stringify(d),
  enveloped: (d: unknown) => JSON.stringify({ok: true, data: d}),
};

for (const [shape, wrap] of Object.entries(SHAPES)) {
  test('envelope: doctor --agent --json, ' + shape + ', reads as healthy', async ($, on) => {
    const clock = mock.clock(on); const statuses = [];
    on('ui.status', (_, e) => { statuses.push(e.text); return {value: undefined}; });
    on('ui.toast', () => ({value: undefined}));
    on('session.start', (_, e) => ({cwd: e.cwd}));
    on('process.run', () => ({value: {exitCode: 0, stdout: wrap(doctor), stderr: ''}}));
    await $.session.start({surface: 'terminal', isInteractive: true, cwd: '/tmp'});
    await clock.advance(60_000);
    expect(statuses).toEqual([]);
  });

  test('envelope: peek --json, ' + shape + ', fills the pane', async ($, on) => {
    on('command.register', () => ({value: {command: 'colloquy'}}));
    on('ui.open', () => ({value: {isPlaced: true}}));
    on('session.start', (_, e) => ({cwd: e.cwd}));
    on('process.run', () => ({value: {exitCode: 0, stdout: wrap(rows), stderr: ''}}));
    await $.session.start({cwd: '/tmp', surface: 'terminal', isInteractive: true});
    await $.command.run({command: 'colloquy', args: ''});
    const ui = await $.ui.mount(PANE);
    expect((await ui.find({type: 'Text', text: /^#7 /}))?.text).toBe('#7 #room claude-marbled-quill 2h');
    expect(await ui.find({type: 'Text', text: /BODY-CANARY/})).toBeFalsy();
    await ui.unmount();
  });
}

test('envelope: an enveloped empty peek reads as no notes', async ($, on) => {
  on('command.register', () => ({value: {command: 'colloquy'}}));
  on('ui.open', () => ({value: {isPlaced: true}}));
  on('session.start', (_, e) => ({cwd: e.cwd}));
  on('process.run', () => ({value: {exitCode: 0, stdout: '{"ok":true,"data":[]}', stderr: ''}}));
  await $.session.start({cwd: '/tmp', surface: 'terminal', isInteractive: true});
  await $.command.run({command: 'colloquy', args: ''});
  const ui = await $.ui.mount(PANE);
  expect((await ui.find({type: 'Text', text: /^no notes$/}))?.text).toBe('no notes');
  await ui.unmount();
});

for (const type of ['fail', 'unreachable'])
  for (const exitCode of [1, 0])
    test('envelope: doctor error ' + type + ', exit ' + exitCode + ', reads as down', async ($, on) => {
      const clock = mock.clock(on); const statuses = [];
      on('ui.status', (_, e) => { statuses.push(e.text); return {value: undefined}; });
      on('ui.toast', () => ({value: undefined}));
      on('session.start', (_, e) => ({cwd: e.cwd}));
      on('process.run', () => ({value: {exitCode, stdout: JSON.stringify({ok: false, error: err(type)}), stderr: ''}}));
      await $.session.start({surface: 'terminal', isInteractive: true, cwd: '/tmp'});
      await clock.advance(60_000);
      expect(statuses).toEqual(['⚠ colloquy: down; briefing off']);
    });

for (const exitCode of [1, 0])
  test('envelope: peek error unreachable, exit ' + exitCode + ', shows the fixed line', async ($, on) => {
    on('command.register', () => ({value: {command: 'colloquy'}}));
    on('ui.open', () => ({value: {isPlaced: true}}));
    on('session.start', (_, e) => ({cwd: e.cwd}));
    on('process.run', () => ({value: {exitCode, stdout: JSON.stringify({ok: false, error: err('unreachable')}), stderr: ''}}));
    await $.session.start({cwd: '/tmp', surface: 'terminal', isInteractive: true});
    await $.command.run({command: 'colloquy', args: ''});
    const ui = await $.ui.mount(PANE);
    expect((await ui.find({type: 'Text', text: /peek unavailable/}))?.text).toBe('colloquy: peek unavailable');
    await ui.unmount();
  });
