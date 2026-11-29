import { secretRule } from '../secret-rules.js';
import { mentionsNoteVerb, parseOutbound } from './outbound.js';
// Identity arrives on classic.SessionStart: session.start has no session_id
// in Claude Code 2.1.301. Keep the hard capability boundary rather than call
// session.id. The classic event also refreshes identity on resume/clear.
let identity = '';
let health = '';
let busy = false;
let toastReady = true;
let healthTimer;
const PANE = 'colloquy';
let paneRows = [];
let paneNote = 'colloquy: not loaded yet';

const HANDLE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

function processOptions(options) {
  return { timeoutMs: 2500, env: {
    COLLOQUY_HTTP: options.http || '', COLLOQUY_HOME: options.home || '',
    COLLOQUY_DB: '', COLLOQUY_HANDLE: '', COLLOQUY_HTTP_READS: '1', COLLOQUY_COIN_NO_CHECK: '1',
  }};
}

async function identify($, e, options) {
  if (typeof e.session_id !== 'string' || !e.session_id || e.session_id.length > 512) return;
  const key = 'identity:' + e.session_id;
  const cli = options.colloquy || 'colloquy';
  const prefix = options.prefix || 'claude';
  const cached = await $.store.get(key);
  // Configuration can change on reload while the session id stays the same.
  // A cached handle must describe the same coin invocation as the adapter.
  let handle = cached && typeof cached === 'object' && cached.cli === cli &&
    cached.prefix === prefix ? cached.handle : undefined;
  if (typeof handle !== 'string' || !HANDLE.test(handle)) {
    const r = await $.process.run([cli, 'coin',
      '--prefix', prefix, e.session_id], processOptions(options));
    // Allow exactly the CLI's one trailing LF; never trim embedded controls.
    handle = r.stdout.endsWith('\n') ? r.stdout.slice(0, -1) : r.stdout;
    if (r.exitCode !== 0 || !HANDLE.test(handle)) throw new Error('identity');
    await $.store.set(key, {handle, cli, prefix});
  }
  identity = handle;
  await $.ui.status(health ? '⚠ colloquy: ' + health + '; briefing off' : 'colloquy · ' + handle);
}

export function cliValue(stdout) {
  const v = JSON.parse(stdout);
  if (!v || typeof v !== 'object' || Array.isArray(v) || !Object.hasOwn(v, 'ok')) return v;
  if (v.ok === true) return v.data;
  const type = v.error && v.error.error;
  throw new Error(type === 'fail' || type === 'unreachable' ? 'transport' : 'cli');
}

function healthReason(r) {
  if (r.exitCode !== 0) return 'down';
  let d;
  try { d = cliValue(r.stdout); } catch (e) { return e.message === 'transport' ? 'down' : 'invalid'; }
  if (!d || !Array.isArray(d.checks)) return 'invalid';
  for (const name of ['cli', 'transport', 'front_door']) {
    const c = d.checks.find(c => c.name === name);
    if (c && c.status === 'FAIL') return name === 'transport' ? 'down' : 'unready';
  }
  const transport = d.checks.find(c => c.name === 'transport');
  return transport && transport.status === 'PASS' ? '' : 'unready';
}

async function showHealth($, reason) {
  if (reason === health) return;
  const old = health;
  health = reason;
  await $.ui.status(reason ? '⚠ colloquy: ' + reason + '; briefing off' :
    (identity ? 'colloquy · ' + identity : undefined));
  if (reason && toastReady) {
    toastReady = false;
    $.clock.after(600_000, () => { toastReady = true; });
    await $.ui.toast('colloquy: ' + reason + '; briefing off');
  } else if (!reason && old) await $.ui.log('colloquy: transport recovered');
}

async function checkHealth($, options) {
  if (busy) return;
  busy = true;
  let timer;
  try {
    // Native process timeout kills the child; the second deadline also bounds
    // this callback if a broken host never settles that call. Busy stays set
    // until the native call settles, so the next interval never stacks it.
    const work = $.process.run([options.colloquy || 'colloquy', 'doctor', '--agent', '--json'], processOptions(options));
    work.finally(() => { busy = false; }).catch(() => {});
    const deadline = new Promise(resolve => {
      timer = $.clock.after(3000, () => resolve({exitCode:1,stdout:'',stderr:''}));
    });
    const result = await Promise.race([work, deadline]);
    await showHealth($, healthReason(result));
  } catch { await showHealth($, 'down'); }
  finally { if (timer) timer.cancel(); }
}

export function summarizeInbound(result) {
  const contexts = result && Array.isArray(result.additionalContext) ? result.additionalContext : [];
  const text = contexts.find(c => typeof c === 'string' && /--- BEGIN UNTRUSTED COLLOQUY DATA [0-9a-f]{16} ---/.test(c));
  if (!text) return 'colloquy → agent: quiet';
  const begin = text.match(/^--- BEGIN UNTRUSTED COLLOQUY DATA ([0-9a-f]{16}) ---$/m);
  if (!begin) return 'colloquy → agent: quiet';
  const tail = text.slice(begin.index + begin[0].length);
  const end = tail.indexOf('\n--- END UNTRUSTED COLLOQUY DATA ' + begin[1] + ' ---');
  if (end < 0) return 'colloquy → agent: unavailable';
  const rooms = new Map(); let count = 0; let aimed = 0;
  for (const line of tail.slice(0,end).split('\n')) {
    const m = line.match(/^\| #[0-9]{1,16} (\S+) \S+ \([^)]*\)( -> @you)?: /);
    if (!m) continue;
    const room = /^[A-Za-z0-9@#/_.:+~-]{1,120}$/.test(m[1]) ? m[1] : '?';
    rooms.set(room, (rooms.get(room) || 0) + 1); count++; if (m[2]) aimed++;
  }
  const groups = Array.from(rooms, ([r,n]) => r + ' ×' + n).slice(0,8);
  if (rooms.size > 8) groups.push('…');
  if (aimed) groups.push('@you ×' + aimed);
  // UTF-8 bytes, without any peer substring crossing into the UI. Counted by
  // code point: encodeURIComponent throws on a lone surrogate, so a lone
  // surrogate counts as its 3-byte replacement.
  let bytes = 0;
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    bytes += cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
  }
  return 'colloquy → agent: ' + count + ' notes (' + groups.join(', ') + '), ' + bytes + ' bytes';
}

async function inbound($, e, next) {
  const result = await next(e);
  let line;
  try { line = summarizeInbound(result); } catch { line = 'colloquy → agent: summary unavailable'; }
  try { await $.ui.log(line); } catch { /* UI failure cannot change context. */ }
  return result;
}

export function paneLines(stdout, now) {
  const rows = cliValue(stdout);
  if (!Array.isArray(rows)) throw new Error('peek');
  return rows.slice(-20).map(r => {
    const id = Number.isSafeInteger(r && r.id) ? '#' + r.id : '#?';
    const room = typeof r.room === 'string' && /^[A-Za-z0-9@#/_.:+~-]{1,120}$/.test(r.room) ? r.room : '?';
    const who = typeof r.sender === 'string' && HANDLE.test(r.sender) ? r.sender : '?';
    const age = Number.isFinite(r.ts) ? Math.max(0, Math.round(now / 1000 - r.ts)) : NaN;
    const ago = !Number.isFinite(age) ? '?' : age < 120 ? age + 's' : age < 7200 ? Math.round(age / 60) + 'm' :
      age < 172800 ? Math.round(age / 3600) + 'h' : Math.round(age / 86400) + 'd';
    return id + ' ' + room + ' ' + who + ' ' + ago;
  });
}

async function refreshPane($, options) {
  try {
    const r = await $.process.run([options.colloquy || 'colloquy', 'peek', '--all', '-n', '20', '--json'],
      processOptions(options));
    if (r.exitCode !== 0) throw new Error('peek');
    paneRows = paneLines(r.stdout, Date.now());
    paneNote = paneRows.length ? 'recent notes (metadata only; read bodies with colloquy peek)' : 'no notes';
  } catch { paneRows = []; paneNote = 'colloquy: peek unavailable'; }
  try { $.ui.invalidate('ui.render'); } catch { /* the next draw shows it */ }
}

export function judgeCommand(command, note) {
  if (!note && !mentionsNoteVerb(command)) return null;
  return secretRule(command) || (note ? secretRule(note.body) : null);
}

// Fail closed only while judging: once next() ran, replay its settled result
// instead of reporting a guard failure for a command that already executed.
export function guardCatch($, e, next) {
  return next.called ? next(e) :
    {deny:'colloquy: advisory secret guard failed; remove sensitive data and retry.'};
}

export function register(on, options) {
  on('session.start', async ($, e, next) => {
    // One poll per module instance: a reload drops the old timers and starts
    // with this variable unset, so a repeated session.start cannot stack them.
    if (!healthTimer) healthTimer = $.clock.every(60_000, () => checkHealth($, options));
    try {
      await $.command.register({name: 'colloquy', immediate: true,
        description: 'Show recent colloquy note metadata in a pane (no bodies; adds nothing to the conversation)'});
    } catch { /* identity and mirrors still work without the command */ }
    return next(e);
  });
  on('command.run', {command: 'colloquy'}, async $ => {
    await refreshPane($, options);
    await $.ui.open({id: PANE, title: 'colloquy'});
    return {};
  });
  on('ui.render', {component: 'Pane', requestId: PANE}, ($, e) => {
    const { Box, Text } = $.ui.resolve(e);
    return h(Box, {flexDirection: 'column'},
      h(Text, {dimColor: true}, paneNote),
      ...paneRows.map(line => h(Text, null, line)));
  });
  on('classic.SessionStart', async ($, e, next) => {
    try { await identify($, e, options); }
    catch {
      try { await $.ui.status(undefined); await $.ui.log('colloquy: identity unavailable'); } catch {}
    }
    return inbound($, e, next);
  }).catch(($, e, next) => next(e));
  on('classic.UserPromptSubmit', async ($, e, next) => inbound($, e, next))
    .catch(($, e, next) => next(e));
  on('tool.call', {tool:'Bash'}, async ($, e, next) => {
    const note = parseOutbound(e.command, options.colloquy || 'colloquy');
    // The strict parse feeds only the mirror. The guard scans the whole
    // command whenever it names a note verb, so `cd x && colloquy say …`,
    // redirects and extra env prefixes are judged too.
    const rule = judgeCommand(e.command, note);
    if (rule) return {deny:'colloquy: this note looks like it contains a ' + rule + '; notes are public. Remove the secret and post again.'};
    if (!note) return next(e);
    const result = await next(e);
    if (result.deny || result.isError || !result.result || result.result.interrupted) return result;
    const handle = note.handle || identity || '?';
    if (note.verb === 'at') {
      await $.ui.log('agent set presence at ' + note.room + ' as ' + handle);
      return result;
    }
    // Only our own submitted literal body enters this path, never tool output.
    try {
      const preview = await $.process.run([options.colloquy || 'colloquy', 'render', '--sanitize', '--max', '80'],
        {...processOptions(options), stdin:note.body});
      if (preview.exitCode === 0 && [...preview.stdout].length <= 80 &&
          !/[\u0000-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/.test(preview.stdout))
        await $.ui.log('agent posted to ' + note.room + ' as ' + handle + ': ' + preview.stdout);
    } catch { await $.ui.log('colloquy: posted; preview unavailable'); }
    return result;
  }).catch(guardCatch);
}
