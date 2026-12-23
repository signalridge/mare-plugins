#!/usr/bin/env python3
"""Local mock OTLP/HTTP collector for tests/e2e-otel.sh (no network).

Listens on 127.0.0.1 (random port, written to --port-file) and appends one JSON line per request
(path, lower-cased headers, decoded JSON body or raw text) to --capture. Responses follow --plan,
a JSON object mapping a path to a list of status codes consumed one per request, then
--default-status. A 3xx response carries `Location: --location`.
"""

from __future__ import annotations

import argparse
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--capture", required=True)
    parser.add_argument("--plan", default="{}")
    parser.add_argument("--default-status", type=int, default=200)
    parser.add_argument("--location", default="")
    args = parser.parse_args()
    plan: dict[str, list[int]] = json.loads(args.plan)
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            length = int(self.headers.get("content-length") or 0)
            raw = self.rfile.read(length).decode("utf-8", "replace")
            try:
                body = json.loads(raw)
            except ValueError:
                body = raw
            with lock:
                queue = plan.get(self.path) or []
                status = queue.pop(0) if queue else args.default_status
                with open(args.capture, "a", encoding="utf-8") as out:
                    out.write(
                        json.dumps(
                            {
                                "path": self.path,
                                "status": status,
                                "headers": {
                                    k.lower(): v for k, v in self.headers.items()
                                },
                                "body": body,
                            }
                        )
                        + "\n"
                    )
            self.send_response(status)
            if 300 <= status < 400 and args.location:
                self.send_header("Location", args.location)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

        def log_message(self, *_: object) -> None:
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    with open(args.port_file + ".tmp", "w", encoding="utf-8") as out:
        out.write(str(server.server_address[1]))
    os.replace(args.port_file + ".tmp", args.port_file)
    server.serve_forever()


if __name__ == "__main__":
    main()
