const HANDLE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const ROOM = /^[A-Za-z0-9@#/_.:+~-]{1,120}$/;

export function parseOutbound(command, cli = 'colloquy') {
  if (typeof command !== 'string' || command.length > 1_048_576) return null;
  const words = []; let word = ''; let quote = ''; let started = false;
  for (let i = 0; i < command.length; i++) {
    const c = command[i];
    if (quote === "'") { if (c === "'") quote = ''; else word += c; started = true; continue; }
    if (quote === '"') {
      if (c === '"') quote = '';
      else if (c === '$' || c === '`') return null;
      else if (c === '\\') { const n = command[++i]; if (!['"', '\\'].includes(n)) return null; word += n; }
      else word += c;
      started = true; continue;
    }
    if (c === "'" || c === '"') { quote = c; started = true; }
    else if (c === ' ' || c === '\t') { if (started) { words.push(word); word = ''; started = false; } }
    else if (c === '\\') { if (++i >= command.length || /[\r\n]/.test(command[i])) return null; word += command[i]; started = true; }
    else if (/[;&|`$()<>\r\n]/.test(c)) return null;
    else if (c === '#' && !started) return null; // unquoted shell comment
    else { word += c; started = true; }
  }
  if (quote) return null;
  if (started) words.push(word);
  let handle = '';
  if (words[0] && words[0].startsWith('COLLOQUY_HANDLE=')) {
    handle = words.shift().slice(16);
    if (!HANDLE.test(handle)) return null;
  }
  if (words[0] !== cli && words[0] !== 'colloquy') return null;
  const verb = words[1]; let args = words.slice(2);
  if (!['say', 'mood', 'at'].includes(verb)) return null;
  if (verb === 'say') {
    while (['-q', '--quiet', '--json'].includes(args[0])) args.shift();
    if (args[0] === '--') args.shift();
    const room = args.shift();
    if (!room || !ROOM.test(room) || !args.length) return null;
    return {verb, room, handle, body: args.join(' ')};
  }
  if (verb === 'mood' && args.length && args[0] !== '--help' && args[0] !== '-h')
    return {verb, room:'mood', handle, body:args.join(' ')};
  if (verb === 'at' && args.length === 1 && ROOM.test(args[0]))
    return {verb, room:args[0], handle, body:''};
  return null;
}

// The guard over-approximates where the mirror under-approximates: any command
// naming colloquy and then a note verb is scanned whole, compound or not.
const NOTE_VERB = /\bcolloquy\b[\s\S]*\b(?:say|mood)\b/;

export function mentionsNoteVerb(command) {
  return typeof command === 'string' && NOTE_VERB.test(command);
}
