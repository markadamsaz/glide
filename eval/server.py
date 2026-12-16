#!/usr/bin/env python3
"""Local server for Glide's test course. Serves the mock apps and records what happens in them.

Only listens on 127.0.0.1. Standard library only.

  GET  /                 the waiting page (the browser tab sits here between tasks)
  GET  /<app>.html       a mock app
  POST /api/event        a mock app reports an event: {"app","type","data","t"}
  GET  /api/events       everything reported since the last reset
  POST /api/reset        forget all events
  GET  /api/nav          {"ver","url"}: where the tab should be (pages follow it)
  POST /api/nav          {"url"}: send the tab somewhere (bumps ver)
"""
import json
import sys
import threading
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

APPS = Path(__file__).resolve().parent / "apps"
LOCK = threading.Lock()
EVENTS = []
NAV = {"ver": 0, "url": "/index.html?v=0"}


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *a, **kw):
        super().__init__(*a, directory=str(APPS), **kw)

    def log_message(self, *a):  # quiet
        pass

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n < 0 or n > 65536:
            return {}
        try:
            return json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return {}

    def do_GET(self):
        if self.path == "/api/events":
            with LOCK:
                return self._json(list(EVENTS))
        if self.path == "/api/nav":
            with LOCK:
                return self._json(dict(NAV))
        if self.path == "/":
            self.path = "/index.html"
        return super().do_GET()

    def do_POST(self):
        b = self._body()
        with LOCK:
            if self.path == "/api/event":
                EVENTS.append({"app": str(b.get("app", "")), "type": str(b.get("type", "")),
                               "data": b.get("data") if isinstance(b.get("data"), dict) else {},
                               "t": b.get("t")})
                return self._json({"ok": True})
            if self.path == "/api/reset":
                EVENTS.clear()
                return self._json({"ok": True})
            if self.path == "/api/nav":
                NAV["ver"] += 1
                url = str(b.get("url", "/index.html"))
                NAV["url"] = url + ("&" if "?" in url else "?") + f"v={NAV['ver']}"
                return self._json(dict(NAV))
        return self._json({"error": "not found"}, 404)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8777
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"Glide test course on http://127.0.0.1:{port}/", flush=True)
    srv.serve_forever()
