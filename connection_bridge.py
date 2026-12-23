"""Official CLI account/model discovery and browser OAuth. Never exports tokens."""
import argparse
import json
import os
from pathlib import Path
import pty
import re
import selectors
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlparse
from ai_bridge import CLI, commands, environment, executable, outdated


def emit(kind, **values):
    print(json.dumps({"type": kind, **values}, ensure_ascii=False), flush=True)


def official_url(value):
    parsed = urlparse(value)
    return parsed.scheme == "https" and parsed.hostname in {
        "auth.openai.com", "auth0.openai.com", "chatgpt.com", "claude.ai",
        "platform.claude.com", "console.anthropic.com", "auth.anthropic.com", "accounts.google.com"}


class JSONProcess:
    def __init__(self, args, cwd):
        self.errors = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(args, cwd=cwd, env=environment(args[0]), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=self.errors)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.proc.stdout, selectors.EVENT_READ)
        self.pending = b""

    def send(self, value):
        try:
            self.proc.stdin.write(json.dumps(value).encode()+b"\n")
            self.proc.stdin.flush()
        except BrokenPipeError:
            pass  # receive() reports why the CLI exited

    def error_text(self):
        self.errors.seek(0)
        return self.errors.read()[-4000:].decode(errors="replace")

    def receive(self, timeout=25):
        deadline = time.monotonic()+timeout
        while True:
            if b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                try:
                    return json.loads(line)
                except json.JSONDecodeError:
                    continue
            if not self.selector.select(max(0, deadline-time.monotonic())):
                raise TimeoutError("연결 확인 시간이 초과됐습니다.")
            data = os.read(self.proc.stdout.fileno(), 65536)
            if not data:
                raise RuntimeError("CLI 연결이 종료됐습니다.")
            self.pending += data

    def close(self):
        self.selector.close()
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill(); self.proc.wait()
        self.errors.close()


class CodexAccount(JSONProcess):
    def __init__(self, cwd):
        super().__init__([executable("codex"), "app-server", "--stdio", "-c", "mcp_servers={}"], cwd)
        self.send({"id": 0, "method": "initialize", "params": {"clientInfo": {
            "name": "lecture_assistant", "title": "Sonar", "version": "2.0.0"}}})
        self.wait_for(0)
        self.send({"method": "initialized"})
        self.number = 0

    def wait_for(self, number):
        while True:
            value = self.receive()
            if value.get("id") == number:
                if "error" in value:
                    raise RuntimeError(value["error"].get("message", "Codex 연결 오류"))
                return value.get("result", {})

    def call(self, method, params):
        self.number += 1
        self.send({"id": self.number, "method": method, "params": params})
        return self.wait_for(self.number)


def model_rows(provider, rows):
    result = []
    for row in rows:
        key = row.get("model", row.get("value", ""))
        if not key or key == "default" or row.get("hidden"):
            continue
        name = row.get("displayName", key)
        if provider == "codex":
            for fragment, label in [("astra", "아스트라"), ("sol", "솔"), ("terra", "테라"), ("luna", "루나")]:
                if fragment in key:
                    name += " · " + label; break
        # Effort levels the account reports for this model (Codex / Claude).
        efforts = [item.get("reasoningEffort", "") for item in row.get("supportedReasoningEfforts", [])] or row.get("supportedEffortLevels", [])
        result.append({"id": key, "name": name, "description": row.get("description", ""), "efforts": [value for value in efforts if value]})
    return result


def status(provider):
    try:
        executable(provider)
    except RuntimeError:
        return {"provider": provider, "installed": False, "connected": False, "status": "CLI 설치가 필요합니다", "models": [], "catalogSource": ""}
    value = {"provider": provider, "installed": True, "connected": False, "status": "OAuth 로그인이 필요합니다", "models": [], "catalogSource": ""}
    with tempfile.TemporaryDirectory(prefix="lecture-account-") as folder:
        if provider == "codex":
            client = CodexAccount(folder)
            try:
                account = client.call("account/read", {"refreshToken": False}).get("account") or {}
                value["connected"] = account.get("type") == "chatgpt"
                if value["connected"]:
                    value["status"] = "ChatGPT 구독 연결됨 · " + account.get("planType", "")
                models, cursor = [], None
                while True:
                    page = client.call("model/list", {"limit": 100, "includeHidden": False, "cursor": cursor})
                    models += page.get("data", [])
                    cursor = page.get("nextCursor")
                    if not cursor:
                        break
                value["models"] = model_rows(provider, models)
                value["catalogSource"] = "Codex 계정에서 조회한 모델"
            finally:
                client.close()
        elif provider == "antigravity":
            program = executable(provider)
            auth = subprocess.run([program, "login", "--status"], env=environment(program), cwd=folder,
                                  capture_output=True, text=True, timeout=20)
            value["connected"] = auth.returncode == 0
            if value["connected"]:
                value["status"] = "Google 계정 연결됨" + (" · Google OAuth" if "Google OAuth" in auth.stdout else "")
            # `agy models` lists the account's picker without a model request.
            listed = subprocess.run([program, "models"], env=environment(program), cwd=folder,
                                    capture_output=True, text=True, timeout=30)
            rows = [line.split("\t", 1) for line in listed.stdout.splitlines() if "\t" in line]
            value["models"] = [{"id": key.strip(), "name": name.strip(), "description": ""} for key, name in rows if key.strip()]
            value["catalogSource"] = "Antigravity에서 조회한 모델"
        else:
            program = executable(provider)
            auth = subprocess.run([program, "auth", "status"], env=environment(program), cwd=folder, capture_output=True, text=True, timeout=15)
            try:
                account = json.loads(auth.stdout)
            except json.JSONDecodeError:
                account = {}
            value["connected"] = bool(account.get("loggedIn") and account.get("authMethod") == "claude.ai")
            if value["connected"]:
                value["status"] = "Claude 구독 연결됨 · " + str(account.get("subscriptionType", ""))
            # The CLI's SDK initialization returns its current model picker
            # without sending a user turn or charging an inference request.
            client = JSONProcess(commands("claude", folder)+["--input-format", "stream-json"], folder)
            try:
                client.send({"type": "control_request", "request_id": "models", "request": {"subtype": "initialize", "hooks": None}})
                while True:
                    message = client.receive()
                    if message.get("type") == "control_response":
                        response = message.get("response", {})
                        if response.get("subtype") != "success":
                            raise RuntimeError("Claude 모델 목록을 읽지 못했습니다.")
                        value["models"] = model_rows(provider, response.get("response", {}).get("models", []))
                        value["catalogSource"] = "Claude Code에서 조회한 모델"
                        break
            except RuntimeError:
                message = outdated(provider, client.error_text())
                if not message:
                    raise
                value.update(connected=False, status="업데이트가 필요합니다", catalogSource=message)
            finally:
                client.close()
    return value


def login(provider):
    emit("message", message="브라우저에서 구독 계정으로 로그인해 주세요.")
    with tempfile.TemporaryDirectory(prefix="lecture-oauth-") as folder:
        if provider == "codex":
            client = CodexAccount(folder)
            try:
                result = client.call("account/login/start", {"type": "chatgpt", "useHostedLoginSuccessPage": True, "appBrand": "codex"})
                url = result.get("authUrl", "")
                if not official_url(url):
                    raise RuntimeError("공식 로그인 주소를 확인하지 못했습니다.")
                emit("url", url=url)
                deadline = time.monotonic()+300
                while time.monotonic() < deadline:
                    event = client.receive(timeout=max(1, deadline-time.monotonic()))
                    if event.get("method") == "account/login/completed":
                        if not event.get("params", {}).get("success"):
                            raise RuntimeError("로그인이 완료되지 않았습니다. 다시 시도해 주세요.")
                        return
                raise TimeoutError("로그인 대기 시간이 초과됐습니다.")
            finally:
                client.close()
        else:
            master, slave = pty.openpty()
            login_args = ["login"] if provider == "antigravity" else ["auth", "login", "--claudeai"]
            program = executable(provider)
            proc = subprocess.Popen([program] + login_args, cwd=folder, env=environment(program), stdin=slave, stdout=slave, stderr=slave)
            os.close(slave)
            selector = selectors.DefaultSelector(); selector.register(master, selectors.EVENT_READ)
            selector.register(sys.stdin, selectors.EVENT_READ)
            received, shown, deadline = "", set(), time.monotonic()+300
            try:
                while proc.poll() is None and time.monotonic() < deadline:
                    for key, _ in selector.select(0.25):
                        if key.fileobj == master:
                            try:
                                data = os.read(master, 65536)
                            except OSError:
                                continue
                            received = (received+data.decode(errors="replace"))[-32768:]
                            plain = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", received)
                            for url in re.findall(r"https://[^\s\x1b<>]+", plain):
                                url = url.rstrip(')."\'')
                                if official_url(url) and url not in shown:
                                    shown.add(url); emit("url", url=url)
                        else:
                            data = os.read(sys.stdin.fileno(), 4096)
                            if data:
                                os.write(master, data)
                            else:
                                selector.unregister(sys.stdin)
                if proc.poll() is None:
                    raise TimeoutError("로그인 대기 시간이 초과됐습니다.")
                if proc.returncode:
                    raise RuntimeError(CLI[provider][1] + " 로그인을 완료하지 못했습니다. 다시 시도해 주세요.")
            finally:
                selector.close(); os.close(master)
                if proc.poll() is None:
                    proc.terminate(); proc.wait(timeout=3)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--provider", choices=list(CLI), required=True)
    parser.add_argument("--action", choices=["status", "login"], default="status")
    args = parser.parse_args()
    try:
        try:
            if os.getsid(0) != os.getpid():
                os.setsid()
        except OSError:
            # Foundation may already launch us as the owned process-group
            # leader, which is sufficient for bounded cancellation.
            pass
        if args.action == "login":
            login(args.provider)
            emit("message", message="로그인을 완료했습니다. 연결 상태를 확인합니다.")
        emit("connection", **status(args.provider))
    except Exception as error:
        emit("error", message=str(error)[:500])
        raise SystemExit(1)


if __name__ == "__main__":
    main()
