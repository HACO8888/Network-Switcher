#!/usr/bin/env python3
"""dns.example.com 後端 API — 跨 resolver 比對查詢 + 快取清除。

只綁 127.0.0.1，由 Caddy 反向代理 /api/*。
"""

import base64
import json
import os
import re
import ssl
import threading
import time
import urllib.parse
import urllib.error
import urllib.request
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import dns.exception
import dns.message
import dns.query
import dns.rcode
import dns.rdatatype

LISTEN = ("127.0.0.1", 8080)

RESOLVERS = [
    {"key": "local", "label": "dns.example.com", "note": "本機解析器", "ip": "127.0.0.1"},
    {"key": "cloudflare", "label": "Cloudflare", "note": "1.1.1.1", "ip": "1.1.1.1"},
    {"key": "google", "label": "Google", "note": "8.8.8.8", "ip": "8.8.8.8"},
]

TYPES = ["A", "AAAA", "CNAME", "MX", "TXT", "NS", "SOA", "CAA", "PTR", "SRV"]

NAME_RE = re.compile(r"^(?=.{1,253}$)(?!-)[A-Za-z0-9_-]{1,63}(?<!-)(\.(?!-)[A-Za-z0-9_-]{1,63}(?<!-))*\.?$")

ADGUARD_URL = "http://127.0.0.1:3001/control/cache_clear"
ADGUARD_USER = os.environ.get("ADGUARD_USER", "admin")
ADGUARD_PASS = os.environ.get("ADGUARD_PASS", "")

CF_PURGE = "https://1.1.1.1/api/v1/purge"
GOOGLE_FLUSH = "https://dns.google/cache"

_hits = defaultdict(deque)
_hits_lock = threading.Lock()


def rate_ok(ip: str, bucket: str, limit: int, window: int = 60) -> bool:
    key = f"{bucket}:{ip}"
    now = time.monotonic()
    with _hits_lock:
        q = _hits[key]
        while q and now - q[0] > window:
            q.popleft()
        if len(q) >= limit:
            return False
        q.append(now)
        return True


def query_one(resolver: dict, name: str, rtype: str) -> dict:
    out = {
        "key": resolver["key"],
        "label": resolver["label"],
        "note": resolver["note"],
        "answers": [],
        "ttl": None,
        "ms": None,
        "rcode": None,
        "error": None,
    }
    started = time.monotonic()
    try:
        q = dns.message.make_query(name, dns.rdatatype.from_text(rtype))
        r = dns.query.udp(q, resolver["ip"], timeout=4.0)
        out["ms"] = round((time.monotonic() - started) * 1000, 1)
        out["rcode"] = dns.rcode.to_text(r.rcode())
        ttls = []
        for rrset in r.answer:
            ttls.append(rrset.ttl)
            for item in rrset:
                out["answers"].append(item.to_text())
        if ttls:
            out["ttl"] = min(ttls)
    except dns.exception.Timeout:
        out["ms"] = round((time.monotonic() - started) * 1000, 1)
        out["error"] = "逾時"
    except Exception as exc:  # noqa: BLE001 — 回報給前端即可
        out["ms"] = round((time.monotonic() - started) * 1000, 1)
        out["error"] = type(exc).__name__
    return out


def flush_adguard() -> dict:
    """清空本機解析器快取。

    注意:必須不帶 body — 帶空 body 會讓 urllib 補上 Content-Type,
    AdGuard 會以 415 拒絕。
    """
    if not ADGUARD_PASS:
        return {"ok": False, "detail": "未設定管理密碼"}
    token = base64.b64encode(f"{ADGUARD_USER}:{ADGUARD_PASS}".encode()).decode()
    req = urllib.request.Request(ADGUARD_URL, method="POST")
    req.add_header("Authorization", f"Basic {token}")
    try:
        with urllib.request.urlopen(req, timeout=6) as resp:
            return {"ok": resp.status == 200, "detail": "整份快取已清空"}
    except urllib.error.HTTPError as exc:
        return {"ok": False, "detail": f"HTTP {exc.code}"}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "detail": type(exc).__name__}


def flush_cloudflare(name: str, rtype: str) -> dict:
    """請 1.1.1.1 重抓該筆記錄。同樣不能帶 body,否則邊緣回 503。"""
    url = f"{CF_PURGE}?{urllib.parse.urlencode({'domain': name, 'type': rtype})}"
    req = urllib.request.Request(url, method="POST")
    req.add_header("User-Agent", "dns.example.com/1.0")
    req.add_header("Accept", "*/*")
    ctx = ssl.create_default_context()
    try:
        with urllib.request.urlopen(req, timeout=8, context=ctx) as resp:
            body = json.loads(resp.read(400).decode("utf-8", "replace") or "{}")
            return {"ok": resp.status == 200, "detail": body.get("msg", f"HTTP {resp.status}")}
    except urllib.error.HTTPError as exc:
        return {"ok": False, "detail": f"HTTP {exc.code}"}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "detail": type(exc).__name__}


class Handler(BaseHTTPRequestHandler):
    server_version = "dns-portal"
    sys_version = ""
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # 靜音預設 stderr 日誌
        pass

    def _client_ip(self) -> str:
        """取 X-Forwarded-For 的最後一段。

        Caddy 會把真實來源附加在客戶端自帶的值後面,取第一段會被偽造繞過限流。
        """
        fwd = self.headers.get("X-Forwarded-For")
        if fwd:
            return fwd.split(",")[-1].strip()
        return self.client_address[0]

    def _send(self, code: int, payload: dict):
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _params(self) -> dict:
        parsed = urllib.parse.urlparse(self.path)
        return {k: v[0] for k, v in urllib.parse.parse_qs(parsed.query).items()}

    def _validate(self, params: dict):
        name = (params.get("name") or "").strip().lower().rstrip(".")
        rtype = (params.get("type") or "A").strip().upper()
        if not name or not NAME_RE.match(name):
            return None, None, "網域格式不正確"
        if rtype not in TYPES:
            return None, None, "不支援的記錄類型"
        return name, rtype, None

    def do_GET(self):  # noqa: N802
        path = urllib.parse.urlparse(self.path).path
        if path == "/api/status":
            self._send(200, {"ok": True, "resolvers": [r["label"] for r in RESOLVERS], "types": TYPES})
            return
        if path == "/api/resolve":
            if not rate_ok(self._client_ip(), "resolve", 30):
                self._send(429, {"error": "查太快了,等一分鐘再試"})
                return
            params = self._params()
            name, rtype, err = self._validate(params)
            if err:
                self._send(400, {"error": err})
                return
            wanted = params.get("resolver")
            targets = [r for r in RESOLVERS if r["key"] == wanted] if wanted else RESOLVERS
            if not targets:
                self._send(400, {"error": "不認識的解析器"})
                return
            with ThreadPoolExecutor(max_workers=len(targets)) as pool:
                results = list(pool.map(lambda r: query_one(r, name, rtype), targets))
            sets = [frozenset(r["answers"]) for r in results if r["error"] is None]
            consistent = len(set(sets)) <= 1 and bool(sets)
            self._send(200, {
                "name": name, "type": rtype, "results": results,
                "consistent": consistent, "compared": len(sets),
            })
            return
        self._send(404, {"error": "no such endpoint"})

    def do_POST(self):  # noqa: N802
        path = urllib.parse.urlparse(self.path).path
        if path != "/api/flush":
            self._send(404, {"error": "no such endpoint"})
            return
        if not rate_ok(self._client_ip(), "flush", 6):
            self._send(429, {"error": "清太頻繁了,等一分鐘再試"})
            return
        length = min(int(self.headers.get("Content-Length") or 0), 2048)
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            self._send(400, {"error": "請求格式錯誤"})
            return
        name, rtype, err = self._validate(payload)
        if err:
            self._send(400, {"error": err})
            return
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_local = pool.submit(flush_adguard)
            f_cf = pool.submit(flush_cloudflare, name, rtype)
            local, cloudflare = f_local.result(), f_cf.result()
        google_url = f"{GOOGLE_FLUSH}?{urllib.parse.urlencode({'name': name, 'type': rtype})}"
        self._send(200, {
            "name": name, "type": rtype,
            "local": local, "cloudflare": cloudflare,
            "google": {"ok": None, "url": google_url, "detail": "需人工通過驗證碼"},
        })


if __name__ == "__main__":
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(LISTEN, Handler).serve_forever()
