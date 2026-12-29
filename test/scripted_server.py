#!/usr/bin/env python3
"""Answers a scripted list of responses and records the requests, for the cases the mock API cannot play.

    python3 scripted_server.py [port]      # default 8766

PUT /__script/<name> with a JSON list of answers ({"status", "headers", "body", "delay"} or {"cut": true}), then call
/<name>/... and read GET /__calls/<name>. Standard library only.
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

scripts, calls = {}, {}


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, raw, headers=None):
        self.send_response(status)
        for name, value in {"Content-Type": "application/json", "Content-Length": str(len(raw)), **(headers or {})}.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(raw)

    def handle_any(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        _, first, rest = (self.path + "/").split("/", 2)
        if first == "__script":
            scripts[rest.strip("/")], calls[rest.strip("/")] = json.loads(raw), []
            return self.reply(200, b"{}")
        if first == "__calls":
            return self.reply(200, json.dumps(calls[rest.strip("/")]).encode())
        calls[first].append({"method": self.command, "path": "/" + rest.rstrip("/"), "body": raw.decode("utf-8", "replace"),
                             "headers": {name.lower(): value for name, value in self.headers.items()}})
        answer = scripts[first].pop(0) if scripts[first] else {"status": 599, "body": '{"code":"SCRIPT_EMPTY"}'}
        if answer.get("cut"):
            self.close_connection = True
            return self.connection.close()
        time.sleep(answer.get("delay", 0))
        self.reply(answer.get("status", 200), answer.get("body", "").encode(), answer.get("headers"))

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = handle_any


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8766), Handler).serve_forever()
