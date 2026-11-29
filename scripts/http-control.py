"""`python3 -m http.server PORT --bind HOST`, minus the reverse DNS lookup.

http.server.HTTPServer.server_bind calls socket.getfqdn(host), which can
block for tens of seconds where reverse DNS is slow (GitHub's macOS
runners), so a control server that should answer within its deadline
never binds in time. This serves the current directory the same way and
binds at once.

  python3 scripts/http-control.py PORT [--bind HOST]
"""
import argparse
import functools
import http.server
import os
import socket
import socketserver
import sys


class Server(http.server.ThreadingHTTPServer):
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = self.server_address[0]
        self.server_port = self.server_address[1]


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("port", type=int)
    ap.add_argument("--bind", default="127.0.0.1")
    args = ap.parse_args(argv)
    family = socket.AF_INET6 if ":" in args.bind else socket.AF_INET
    cls = type("Server", (Server,), {"address_family": family})
    handler = functools.partial(http.server.SimpleHTTPRequestHandler,
                                directory=os.getcwd())
    with cls((args.bind, args.port), handler) as srv:
        srv.serve_forever()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
