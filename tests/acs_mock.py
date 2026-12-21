#!/usr/bin/env python3
"""Mock Azure Communication Services e-mail endpoint for tests.

Verifies the HMAC-SHA256 signature exactly like the service (recomputes it from the access key),
records accepted messages as JSON lines, honours repeatability-request-id, and answers
202 + Operation-Location, then 'Succeeded' on the operation poll.
  python3 acs_mock.py PORT KEY_B64 MESSAGES_FILE [FAIL_FIRST_N_WITH_503]
"""
from __future__ import annotations
import base64, hashlib, hmac, json, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, KEY, OUT = int(sys.argv[1]), sys.argv[2], sys.argv[3]
FAIL_FIRST = int(sys.argv[4]) if len(sys.argv) > 4 else 0
seen, lock, counter = {}, threading.Lock(), {"n": 0}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _auth_ok(self, body: bytes) -> str | None:
        h = {k.lower(): v for k, v in self.headers.items()}
        want_hash = base64.b64encode(hashlib.sha256(body).digest()).decode()
        if h.get("x-ms-content-sha256") != want_hash:
            return "content hash mismatch"
        sts = "%s\n%s\n%s;%s;%s" % (self.command, self.path, h.get("x-ms-date"), h.get("host"), want_hash)
        sig = base64.b64encode(hmac.new(base64.b64decode(KEY), sts.encode(), hashlib.sha256).digest()).decode()
        expected = "HMAC-SHA256 SignedHeaders=x-ms-date;host;x-ms-content-sha256&Signature=%s" % sig
        return None if h.get("authorization") == expected else "bad signature"

    def _send(self, code, obj, headers=None):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        problem = self._auth_ok(body)
        if problem:
            return self._send(401, {"error": {"code": "Denied", "message": problem}})
        if not self.path.startswith("/emails:send?api-version="):
            return self._send(404, {"error": {"message": "unknown path"}})
        with lock:
            counter["n"] += 1
            if counter["n"] <= FAIL_FIRST:
                return self._send(503, {"error": {"message": "try later"}}, {"Retry-After": "1"})
            rid = self.headers.get("repeatability-request-id")
            msg = json.loads(body)
            if rid in seen:  # repeatable request: same result, not delivered twice
                return self._send(202, {"id": seen[rid], "status": "Running"},
                                  {"Operation-Location": "http://127.0.0.1:%d/emails/operations/%s" % (PORT, seen[rid]), "Retry-After": "1"})
            seen[rid] = rid
            with open(OUT, "a") as fh:
                fh.write(json.dumps({"rid": rid, "message": msg}) + "\n")
        self._send(202, {"id": rid, "status": "Running"},
                   {"Operation-Location": "http://127.0.0.1:%d/emails/operations/%s?api-version=2023-03-31" % (PORT, rid), "Retry-After": "1"})

    def do_GET(self):
        problem = self._auth_ok(b"")
        if problem:
            return self._send(401, {"error": {"message": problem}})
        op = self.path.split("/emails/operations/")[1].split("?")[0]
        self._send(200, {"id": op, "status": "Succeeded"})


ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
