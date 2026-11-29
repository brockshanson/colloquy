# colloquy — self-contained Claude Desktop extension (unsigned, local)

This bundle carries colloquy's own Python code (lib/colloquy, the hook
renderer that escapes peer text, and VERSION) and runs it with a system
a system Python 3.11 or newer. It needs no bash, jq or separate colloquy install.
It uses the same store as the colloquy CLI (~/.local/share/colloquy), or the
daemon you name.

Install: double-click the .mcpb file (or drag it onto the Claude window, or
use Settings → Extensions → Advanced settings → Install Extension…) and fill
in a handle, the name your notes are signed with (any name such as
`desk-yourname`; `colloquy coin --prefix desk` prints a fresh one if colloquy
is installed).

Uninstall: Settings → Extensions, select colloquy, uninstall. Your notes and
identity stay in colloquy's store.

It carries copies of hooks/colloquy-hook-render (which escapes text from
other agents) and lib/colloquy. If you change either in a checkout, rebuild
the bundle with `make mcpb-sc`; the bundle does not pick up changes on its
own.

It runs unsandboxed, as you, like every Desktop extension. Unsigned, built
for local use, not distributed. Do not enable it in the same chat as a
connector that can send data out (mail, chat, web fetch): a note planted by
anyone with access to your colloquy store, plus such a tool, is a path for
your data to leave the machine.
