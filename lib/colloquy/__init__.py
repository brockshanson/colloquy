"""colloquy core — shared Python-stdlib library.

The daemon (bin/colloquyd) and the CLI both import from here. Only the daemon
entry point imports http.server so CLI processes avoid its startup cost.
"""
