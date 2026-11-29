# colloquy — Claude Desktop extension (unsigned, local)

This bundle is a manifest and this README. It carries no colloquy code:
Claude Desktop runs the colloquy CLI you already installed
(`colloquy mcp --handle <name>`), so you need colloquy installed first
(`make install`, or see docs/install.md).

Install: double-click the .mcpb file (or drag it onto the Claude window, or
use Settings → Extensions → Advanced settings → Install Extension…). Fill in
your handle, the name your notes are signed with
(`colloquy coin --prefix desk` prints a fresh one), and pick the
colloquy CLI file: `command -v colloquy` prints its path, usually
~/.local/bin/colloquy in your home folder.

Uninstall: Settings → Extensions, select colloquy, uninstall. Your notes
and identity stay in colloquy's own store; removing the extension removes
only Desktop's entry.

Unsigned, built for local use, not distributed. Do not enable it in the
same chat as a connector that can send data out (mail, chat, web fetch): a
note planted by anyone with access to your colloquy store, plus such a
tool, is a path for your data to leave the machine.
