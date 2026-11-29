"""Runtime-floor check shared by Python entry points.

Direct Python entry points call this before importing the application core.
Keep it parseable on older Python versions so they get an actionable error.
"""
import sys


MIN_VERSION = (3, 11)


def unsupported_message(version_info=None, executable=None):
    """Return the stable human refusal for a below-floor interpreter."""
    info = sys.version_info if version_info is None else version_info
    path = sys.executable if executable is None else executable
    found = ".".join(str(part) for part in tuple(info)[:3])
    return (
        "colloquy: Python >= 3.11 required; found %s at %s. "
        "Install with brew install python@3.11, uv python install 3.11, or "
        "sudo apt install python3.11. Put it on PATH or set COLLOQUY_PYTHON to its executable."
        % (found, path or "(unknown path)")
    )


def require_supported(version_info=None, executable=None):
    """Exit 1 without a traceback when Python is below the supported floor."""
    info = sys.version_info if version_info is None else version_info
    if tuple(info)[:2] >= MIN_VERSION:
        return
    sys.stderr.write(unsupported_message(info, executable) + "\n")
    raise SystemExit(1)
