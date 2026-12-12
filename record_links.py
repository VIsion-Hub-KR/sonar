"""Notion-compatible local record links. No cloud, transcript upload or polling.

launchd holds the loopback socket while idle. This process only runs briefly
after a link is opened. A GET/Notion preview never opens the app; a visible
top-level browser page sends the one-time POST that hands the ID to macOS.
"""
import argparse
import ctypes
import html
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import plistlib
import secrets
import socket
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlsplit
from uuid import UUID

PORT = 49387
LABEL = "com.visionhub.lecture-record-links"
ORIGIN = f"http://127.0.0.1:{PORT}"
TABS = {"document", "summary", "record", "transcript"}
APP = Path("/Applications/Sonar.app")


def record_target(path):
    value = urlsplit(path)
    parts = value.path.split("/")
    query = parse_qs(value.query, keep_blank_values=True)
    if len(parts) != 3 or parts[1] != "record" or set(query) - {"view"}:
        raise ValueError("올바른 기록 링크가 아닙니다.")
    try:
        record_id = str(UUID(parts[2])).upper()
    except (ValueError, AttributeError):
        raise ValueError("올바른 기록 ID가 아닙니다.") from None
    views = query.get("view", ["document"])
    if len(views) != 1 or views[0] not in TABS:
        raise ValueError("지원하지 않는 기록 보기입니다.")
    return record_id, views[0]


def native_url(record_id, tab):
    return f"lecturehelper://record/{record_id}?view={tab}"


class RecordHandler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(5)

    def log_message(self, *_):
        pass

    def valid_host(self):
        return self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"

    def send_body(self, code, body, nonce=None):
        raw = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        script = f"'nonce-{nonce}'" if nonce else "'none'"
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; "
                         f"script-src {script}; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(raw)

    def do_HEAD(self):
        if not self.valid_host():
            self.send_body(403, "허용되지 않는 주소입니다."); return
        try:
            record_target(self.path)
        except ValueError:
            self.send_body(404, "기록 링크를 확인해 주세요."); return
        self.send_body(200, "Sonar 기록 링크")

    def do_GET(self):
        if not self.valid_host():
            self.send_body(403, "허용되지 않는 주소입니다."); return
        if self.path == "/health":
            self.send_body(200, "lecture-record-links-v1"); return
        try:
            record_id, tab = record_target(self.path)
        except ValueError as error:
            self.send_body(404, html.escape(str(error))); return
        # Expire old one-time browser tokens and bound memory even if a page
        # is previewed often. No record text is read by this service.
        now = time.monotonic()
        self.server.tokens = {k: v for k, v in self.server.tokens.items() if v[2] > now}
        if len(self.server.tokens) >= 128:
            self.send_body(429, "잠시 후 다시 열어 주세요."); return
        token, nonce = secrets.token_urlsafe(24), secrets.token_urlsafe(18)
        self.server.tokens[token] = (record_id, tab, now + 60)
        body = '''<!doctype html><html lang="ko"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Sonar에서 열기</title>
<style>body{font:16px -apple-system,sans-serif;color:#20343a;background:#f7faf8;max-width:560px;margin:15vh auto;padding:24px}button{background:#0b7164;color:white;border:0;border-radius:12px;padding:14px 20px;font:inherit;cursor:pointer}p{line-height:1.6}</style>
<h2>Sonar에서 기록 열기</h2><p id="status">해당 기록을 열고 있습니다.</p>
<button id="open">Sonar에서 열기</button><p>기록이 열리면 이 탭을 닫아도 됩니다.</p>
<script nonce="NONCE">
let started=false;
async function openRecord(){
 if(started || document.visibilityState!=='visible' || window.top!==window) return;
 started=true;
 try {
  const r=await fetch('/open',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({token:TOKEN})});
  const text=await r.text(); if(!r.ok) throw new Error(text);
  document.getElementById('status').textContent='기록을 열었습니다. Sonar 창을 확인하세요.';
  document.getElementById('open').hidden=true;
 } catch(e){ document.getElementById('status').textContent=e.message; }
}
document.getElementById('open').onclick=()=>{if(started) location.reload(); else openRecord();};
document.addEventListener('visibilitychange',openRecord);openRecord();
</script></html>'''.replace("NONCE", nonce).replace("TOKEN", json.dumps(token))
        self.send_body(200, body, nonce)

    def do_POST(self):
        origin = f"http://127.0.0.1:{self.server.server_port}"
        if not self.valid_host() or self.path != "/open" or self.headers.get("Origin") != origin:
            self.send_body(403, "허용되지 않는 요청입니다."); return
        try:
            size = int(self.headers.get("Content-Length", "0"))
            if not 0 < size <= 512:
                raise ValueError()
            token = json.loads(self.rfile.read(size))["token"]
            if not isinstance(token, str):
                raise ValueError()
            target = self.server.tokens.pop(token, None)
            if target is None or target[2] < time.monotonic():
                self.send_body(410, "링크 화면을 새로 고친 뒤 다시 열어 주세요."); return
        except (ValueError, KeyError, TypeError):
            self.send_body(400, "요청을 확인해 주세요."); return
        try:
            self.server.opener(native_url(target[0], target[1]))
        except Exception:
            self.send_body(503, "Sonar를 열지 못했습니다. 앱 설치 상태를 확인해 주세요."); return
        self.send_body(200, "기록을 열었습니다.")


def open_app(url):
    subprocess.run(["/usr/bin/open", "-b", "com.visionhub.locallecture", url], check=True, timeout=15,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def serve():
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    fds, count = ctypes.POINTER(ctypes.c_int)(), ctypes.c_size_t()
    lib.launch_activate_socket.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.POINTER(ctypes.c_int)), ctypes.POINTER(ctypes.c_size_t)]
    code = lib.launch_activate_socket(b"RecordLinks", ctypes.byref(fds), ctypes.byref(count))
    if code or count.value != 1:
        raise RuntimeError(f"기록 링크 소켓을 받지 못했습니다: {code}")
    fd = fds[0]
    lib.free.argtypes = [ctypes.c_void_p]; lib.free(fds)
    server = HTTPServer(("127.0.0.1", PORT), RecordHandler, bind_and_activate=False)
    server.socket.close(); server.socket = socket.socket(fileno=fd)
    server.server_address = server.socket.getsockname(); server.server_name = "127.0.0.1"; server.server_port = PORT
    server.tokens = {}; server.opener = open_app; server.timeout = 3
    # launchd owns the listening socket. No Python worker stays resident while
    # the app records; after a quiet interval this worker exits again.
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        before = len(server.tokens)
        server.handle_request()
        if len(server.tokens) != before:
            deadline = time.monotonic() + 20
    server.server_close()


def install(app=APP):
    app = Path(app)
    script = app / "Contents/Resources/record_links.py"
    if not script.is_file():
        raise ValueError("기록 링크 수신 파일이 없습니다.")
    folder = Path.home()/"Library/LaunchAgents"; folder.mkdir(parents=True, exist_ok=True)
    target = folder/(LABEL+".plist")
    config = {"Label": LABEL, "ProgramArguments": [sys.executable, "-B", str(script), "serve"],
              "Sockets": {"RecordLinks": {"SockNodeName": "127.0.0.1", "SockServiceName": str(PORT),
                                           "SockFamily": "IPv4", "SockType": "stream", "SockProtocol": "TCP"}},
              "ProcessType": "Background", "Nice": 10, "ExitTimeOut": 5}
    payload = plistlib.dumps(config)
    changed = not target.exists() or target.read_bytes() != payload
    domain = f"gui/{os.getuid()}"
    loaded = subprocess.run(["launchctl", "print", domain+"/"+LABEL], capture_output=True).returncode == 0
    if changed:
        if loaded:
            subprocess.run(["launchctl", "bootout", domain, str(target)], check=True)
        target.write_bytes(payload); loaded = False
    if not loaded:
        subprocess.run(["launchctl", "bootstrap", domain, str(target)], check=True)
    print(f"Record links ready: {ORIGIN} (on demand)")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["serve", "install"])
    args = parser.parse_args()
    serve() if args.command == "serve" else install()
