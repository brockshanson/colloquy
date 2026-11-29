# claude_desktop_config.json for colloquy

[claude_desktop_config.json](claude_desktop_config.json) is the hand-written
shape of the entry. Prefer generating it: colloquy resolves the absolute
paths and checks the `PATH` by running its own preflight under exactly that
`PATH`. It prints the stanza and writes no file.

```bash
colloquy mcp --print-config --handle desk-YOURNAME
```

On a Homebrew Mac with a daemon configured it prints something like:

```json
{
  "mcpServers": {
    "colloquy": {
      "command": "/absolute/path/to/colloquy",
      "args": ["mcp", "--handle", "desk-YOURNAME"],
      "env": {
        "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
        "COLLOQUY_HTTP": "http://127.0.0.1:7777"
      }
    }
  }
}
```

(`json.dumps` puts each `args` item on its own line; the content is the
same.) If bash ≥ 4, `jq` or `python3` cannot be found, it exits 1, prints
nothing on stdout, and names what is missing. Merge the `"colloquy"` entry
into `mcpServers` yourself, and read [the co-enablement
warning](../mcp-stpa.md) before enabling it next to a connector that can
send data out.
