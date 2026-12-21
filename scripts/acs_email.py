#!/usr/bin/env python3
"""Azure Communication Services (ACS) Email client - Python 3.8+ standard library only.

Configuration (environment):
  ACS_HOST     ACS resource endpoint, e.g. myacs.india.communication.azure.com (https:// optional)
  ACS_KEY      ACS access key (Base64, "Keys" blade of the Communication Services resource)
  ACS_FROM     sender address of a verified/connected email domain, e.g. DoNotReply@<guid>.azurecomm.net
  ACS_FROM_NAME        optional display name for the sender (shown by most mail clients)
  ACS_API_VERSION      optional, default 2023-03-31
  ACS_CONNECTION_STRING optional alternative to ACS_HOST + ACS_KEY ("endpoint=https://...;accesskey=...")

Requests are signed with HMAC-SHA256 (x-ms-date;host;x-ms-content-sha256), exactly as documented
for ACS REST calls. Sending is asynchronous: the API answers 202 with an Operation-Location that is
polled until Succeeded / Failed. `repeatability-request-id` makes retries idempotent.

CLI (manual test):
  python3 scripts/acs_email.py --to you@example.com --subject "ACS test" --text "hello" [--attach file.txt]
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import mimetypes
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path

DEFAULT_API_VERSION = "2023-03-31"
MAX_MESSAGE_BYTES = 7 * 1024 * 1024  # ~10 MB total limit incl. Base64 overhead -> keep raw size < 7 MB
ALLOWED_TYPES = {  # extensions ACS documents as accepted attachment types (subset we use)
    ".txt": "text/plain", ".csv": "text/csv", ".json": "application/json", ".zip": "application/zip",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", ".pdf": "application/pdf",
    ".log": "text/plain", ".xml": "text/xml",
}
TERMINAL = {"Succeeded", "Failed", "Canceled"}


class AcsError(Exception):
    pass


def rfc1123(now: datetime | None = None) -> str:
    """RFC 1123 date independent of the process locale."""
    d = now or datetime.now(timezone.utc)
    days = ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"]
    months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    return "%s, %02d %s %04d %02d:%02d:%02d GMT" % (days[d.weekday()], d.day, months[d.month - 1], d.year,
                                                    d.hour, d.minute, d.second)


def sign(method: str, host: str, path_and_query: str, body: bytes, key_b64: str, date: str | None = None) -> dict:
    """Return the headers ACS needs for HMAC-SHA256 authentication."""
    date = date or rfc1123()
    content_hash = base64.b64encode(hashlib.sha256(body).digest()).decode()
    string_to_sign = "%s\n%s\n%s;%s;%s" % (method.upper(), path_and_query, date, host, content_hash)
    try:
        key = base64.b64decode(key_b64, validate=True)
    except (ValueError, TypeError) as exc:
        raise AcsError("ACS_KEY is not valid Base64 (copy the access key from the ACS 'Keys' blade)") from exc
    signature = base64.b64encode(hmac.new(key, string_to_sign.encode("utf-8"), hashlib.sha256).digest()).decode()
    return {
        "x-ms-date": date,
        "x-ms-content-sha256": content_hash,
        "Authorization": "HMAC-SHA256 SignedHeaders=x-ms-date;host;x-ms-content-sha256&Signature=%s" % signature,
    }


def attachment(path: str | Path, name: str | None = None) -> dict:
    p = Path(path)
    ext = p.suffix.lower()
    ctype = ALLOWED_TYPES.get(ext) or mimetypes.guess_type(p.name)[0]
    if ext not in ALLOWED_TYPES:
        raise AcsError("attachment type %s is not in the allowed list (%s)" % (ext or "?", ", ".join(sorted(ALLOWED_TYPES))))
    data = p.read_bytes()
    return {"name": name or p.name, "contentType": ctype, "contentInBase64": base64.b64encode(data).decode(), "_size": len(data)}


class AcsEmailClient:
    def __init__(self, host: str, key: str, sender: str, sender_name: str | None = None,
                 api_version: str = DEFAULT_API_VERSION, timeout: int = 60):
        if not host or not key or not sender:
            raise AcsError("ACS_HOST, ACS_KEY and ACS_FROM must all be set")
        parsed = urllib.parse.urlparse(host if "://" in host else "https://" + host)
        self.scheme = parsed.scheme or "https"
        self.host = parsed.netloc  # host[:port] - exactly what is signed and sent
        self.key = key.strip()
        self.sender = sender.strip()
        self.sender_name = sender_name
        self.api_version = api_version
        self.timeout = timeout

    @classmethod
    def from_env(cls) -> "AcsEmailClient":
        host, key = os.environ.get("ACS_HOST", ""), os.environ.get("ACS_KEY", "")
        cs = os.environ.get("ACS_CONNECTION_STRING", "")
        if cs and not (host and key):
            parts = dict(p.split("=", 1) for p in cs.split(";") if "=" in p)
            host = host or parts.get("endpoint", "")
            key = key or parts.get("accesskey", "")
        return cls(host, key, os.environ.get("ACS_FROM", ""), os.environ.get("ACS_FROM_NAME") or None,
                   os.environ.get("ACS_API_VERSION", DEFAULT_API_VERSION))

    # ------------------------------------------------------------------ HTTP
    def _request(self, method: str, path: str, body: dict | None = None, extra: dict | None = None):
        q = urllib.parse.urlencode({"api-version": self.api_version})
        path_and_query = "%s?%s" % (path, q)
        data = json.dumps(body).encode("utf-8") if body is not None else b""
        headers = {"Content-Type": "application/json", "Accept": "application/json", "User-Agent": "central-patch/1.0"}
        headers.update(sign(method, self.host, path_and_query, data, self.key))
        headers.update(extra or {})
        req = urllib.request.Request("%s://%s%s" % (self.scheme, self.host, path_and_query),
                                     data=data if method != "GET" else None, method=method, headers=headers)
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            raw = resp.read()
            return resp.status, dict(resp.headers), (json.loads(raw) if raw else {})

    def _with_retries(self, fn, attempts: int = 5):
        delay = 2
        for i in range(attempts):
            try:
                return fn()
            except urllib.error.HTTPError as exc:
                detail = exc.read().decode("utf-8", "replace")[:500]
                if exc.code in (401, 403):
                    raise AcsError("ACS rejected the credentials (HTTP %s): check ACS_HOST and ACS_KEY. %s" % (exc.code, detail))
                if exc.code == 429 or exc.code >= 500:
                    wait = int(exc.headers.get("Retry-After") or delay)
                    time.sleep(min(wait, 60))
                    delay = min(delay * 2, 60)
                    continue
                raise AcsError("ACS request failed (HTTP %s): %s" % (exc.code, detail))
            except (urllib.error.URLError, TimeoutError, OSError) as exc:
                if i == attempts - 1:
                    raise AcsError("ACS endpoint unreachable: %s" % exc)
                time.sleep(delay)
                delay = min(delay * 2, 60)
        raise AcsError("ACS request failed after %d attempts" % attempts)

    # ------------------------------------------------------------------ API
    def send(self, to: list[str], subject: str, text: str, html: str | None = None, cc: list[str] | None = None,
             bcc: list[str] | None = None, attachments: list[dict] | None = None, reply_to: list[str] | None = None,
             idempotency_key: str | None = None, wait: bool = True, poll_timeout: int = 300) -> dict:
        """Send one message. Returns {"id", "status", "error"}. Raises AcsError on request errors."""
        if not to:
            raise AcsError("at least one To recipient is required")
        atts = list(attachments or [])
        total = sum(a.get("_size", 0) for a in atts) + len(text.encode()) + len((html or "").encode())
        dropped = []
        while atts and total > MAX_MESSAGE_BYTES:  # keep under the ACS size limit: drop the largest
            big = max(atts, key=lambda a: a.get("_size", 0))
            atts.remove(big)
            total -= big.get("_size", 0)
            dropped.append(big["name"])
        if dropped:
            note = "\n\nNot attached (message size limit): %s - see the workflow artifacts." % ", ".join(dropped)
            text += note
            if html:
                html += "<p><i>%s</i></p>" % note.strip()
        body = {
            "senderAddress": self.sender,
            "recipients": {"to": [{"address": a} for a in to], "cc": [{"address": a} for a in cc or []],
                           "bcc": [{"address": a} for a in bcc or []]},
            "content": {"subject": subject, "plainText": text},
            "userEngagementTrackingDisabled": True,
        }
        if html:
            body["content"]["html"] = html
        if reply_to:
            body["replyTo"] = [{"address": a} for a in reply_to]
        if atts:
            body["attachments"] = [{k: v for k, v in a.items() if not k.startswith("_")} for a in atts]
        # Same key => same repeatability-request-id => ACS treats a retry as the same request.
        rid = str(uuid.uuid5(uuid.NAMESPACE_URL, idempotency_key)) if idempotency_key else str(uuid.uuid4())
        extra = {"repeatability-request-id": rid, "repeatability-first-sent": rfc1123(), "Operation-Id": rid}
        status, headers, resp = self._with_retries(lambda: self._request("POST", "/emails:send", body, extra))
        op_id = resp.get("id") or rid
        result = {"id": op_id, "status": resp.get("status", "Running"), "error": None, "dropped_attachments": dropped,
                  "http_status": status}
        if not wait:
            return result
        deadline = time.time() + poll_timeout
        delay = int({k.lower(): v for k, v in headers.items()}.get("retry-after", 5) or 5)
        while result["status"] not in TERMINAL and time.time() < deadline:
            time.sleep(min(max(delay, 1), 30))
            _, h2, st = self._with_retries(lambda: self._request("GET", "/emails/operations/%s" % urllib.parse.quote(op_id)))
            result["status"] = st.get("status", result["status"])
            if st.get("error"):
                result["error"] = st["error"].get("message") or json.dumps(st["error"])
            delay = int({k.lower(): v for k, v in h2.items()}.get("retry-after", 5) or 5)
        if result["status"] not in TERMINAL:
            result["status"] = "Timeout"
        return result


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description="Send an e-mail through Azure Communication Services")
    p.add_argument("--to", action="append", required=True)
    p.add_argument("--cc", action="append", default=[])
    p.add_argument("--subject", required=True)
    p.add_argument("--text", required=True)
    p.add_argument("--html")
    p.add_argument("--attach", action="append", default=[])
    p.add_argument("--no-wait", action="store_true")
    a = p.parse_args(argv)
    try:
        client = AcsEmailClient.from_env()
        res = client.send(a.to, a.subject, a.text, a.html, a.cc, attachments=[attachment(f) for f in a.attach],
                          wait=not a.no_wait)
    except AcsError as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 1
    print(json.dumps(res, indent=2))
    return 0 if res["status"] in ("Succeeded", "Running", "NotStarted") else 1


if __name__ == "__main__":
    sys.exit(main())
