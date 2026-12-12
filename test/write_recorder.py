#!/usr/bin/env python3
"""Stand-in endpoints for a Telegraf client test run.

Listens on the test output port (default 8086) and answers every request
there like an InfluxDB v1 write endpoint, printing "TEST-WRITE <path>
<first line of the body>". Also listens on the ports the production output
uses (default 443 and 80) and prints "PRODUCTION-CONNECTION <port> <peer>"
for every connection to them, without answering. Run it where the production
host name resolves to it, so a test run that would have written to
production shows up as a PRODUCTION-CONNECTION line instead.
"""

import argparse
import gzip
import http.server
import socket
import socketserver
import sys
import threading


def log(line):
    """Prints one result line straight away."""
    print(line, flush=True)


class WriteHandler(http.server.BaseHTTPRequestHandler):
    """Accepts any request as an InfluxDB write and records it."""

    def _read_body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    self.rfile.readline()
                    break
                body += self.rfile.read(size)
                self.rfile.readline()
        else:
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)
        if self.headers.get("Content-Encoding", "").lower() == "gzip":
            body = gzip.decompress(body)
        return body.decode("utf-8", "replace")

    def _record(self):
        body = self._read_body()
        first_line = body.splitlines()[0] if body else ""
        log(f"TEST-WRITE {self.path} {first_line}")
        self.send_response(204)
        self.end_headers()

    def do_POST(self):  # pylint: disable=invalid-name
        """Records an InfluxDB write."""
        self._record()

    def do_GET(self):  # pylint: disable=invalid-name
        """Answers a ping or a query as if it had been accepted."""
        self._record()

    def log_message(self, format, *args):  # pylint: disable=redefined-builtin
        """Keeps the default access log off stdout."""


class ConnectionHandler(socketserver.BaseRequestHandler):
    """Records a connection to a production port and closes it."""

    def handle(self):
        port = self.server.server_address[1]
        log(f"PRODUCTION-CONNECTION {port} {self.client_address[0]}")


class ConnectionServer(socketserver.ThreadingTCPServer):
    """A threaded TCP server that can be restarted on the same port."""

    allow_reuse_address = True
    daemon_threads = True


def main():
    """Starts every listener and serves until killed."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--test-port", type=int, default=8086)
    parser.add_argument(
        "--production-port", type=int, action="append", dest="production_ports"
    )
    args = parser.parse_args()

    test_address = (args.bind, args.test_port)
    servers = [http.server.ThreadingHTTPServer(test_address, WriteHandler)]
    for port in args.production_ports or [443, 80]:
        servers.append(ConnectionServer((args.bind, port), ConnectionHandler))

    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    log(f"READY {socket.gethostname()}")
    try:
        servers[0].serve_forever()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
