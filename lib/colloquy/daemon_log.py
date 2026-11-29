"""Daemon logging: UTC, one physical line per record, and bounded files."""
import logging
from logging.handlers import RotatingFileHandler
import os
import re
import sys
import time

MAX_BYTES = 10 * 1024 * 1024
BACKUPS = 5


class PrivateRotatingFileHandler(RotatingFileHandler):
    def _open(self):
        fd = os.open(self.baseFilename, os.O_CREAT | os.O_APPEND | os.O_WRONLY |
                     getattr(os, "O_NOFOLLOW", 0), 0o600)
        return os.fdopen(fd, "a", encoding="utf-8")


def configure(path=None, max_bytes=MAX_BYTES, backups=BACKUPS, stream=None):
    logger = logging.getLogger("colloquyd")
    logger.setLevel(logging.INFO)
    logger.propagate = False
    for handler in logger.handlers[:]:
        logger.removeHandler(handler)
        handler.close()
    handler = None
    failed = None
    if path:
        try:
            # Open privately before the handler, retaining an existing file's mode.
            fd = os.open(path, os.O_CREAT | os.O_APPEND | os.O_WRONLY |
                         getattr(os, "O_NOFOLLOW", 0), 0o600)
            os.close(fd)
            handler = PrivateRotatingFileHandler(path, maxBytes=max_bytes,
                                          backupCount=backups, encoding="utf-8")
        except OSError as exc:
            failed = "%s: %s" % (path, exc.strerror or exc.__class__.__name__)
    if handler is None:
        handler = logging.StreamHandler(stream or sys.stderr)
    formatter = logging.Formatter("%(asctime)sZ pid=%(process)d %(message)s",
                                  datefmt="%Y-%m-%dT%H:%M:%S")
    formatter.converter = time.gmtime
    handler.setFormatter(formatter)
    logger.addHandler(handler)
    if failed:
        logger.info("log file unavailable, logging to stderr: %s", failed)
        logger.info("  try: create the directory, or fix COLLOQUY_LOG_FILE")
    return logger


_UNSAFE = re.compile("[\x00-\x08\x0a-\x1f\x7f-\x9f\u061c\u200e\u200f"
                     "\u2028\u2029\u202a-\u202e\u2066-\u2069\ud800-\udfff]")


def _escape(match):
    code = ord(match.group())
    return "\\x%02x" % code if code < 0x100 else "\\u%04x" % code


def write(logger, *values, **kwargs):
    text = " ".join(str(value) for value in values)
    for line in text.splitlines():
        logger.info(_UNSAFE.sub(_escape, line))
