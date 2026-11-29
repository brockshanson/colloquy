"""Entry point of the self-contained colloquy Desktop extension.
Claude Desktop runs this with a system Python meeting the bundle's declared runtime requirement.
Every path is anchored on this file, never on the working directory
(Desktop starts it with cwd "/"). It runs `colloquy mcp` with the core
engine: the CLI's verb code in-process, no bash, jq or subprocess."""
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "lib"))
from colloquy.runtime import require_supported

require_supported()
sys.dont_write_bytecode = True

from colloquy import mcp  # noqa: E402  (needs the path above)

if __name__ == "__main__":
    sys.exit(mcp.main(["--engine", "core"] + sys.argv[1:]))
