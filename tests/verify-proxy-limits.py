#!/usr/bin/env python3
"""ai-proxy against a hostile guest: malformed requests, path tricks, memory and broken streams."""
import http.server
import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
CAP = "ai_cap_test_token_0123456789abcdef"
received = []


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        received.append((self.path, {k.lower() for k in self.headers}, body))
        if b"cut" in body:
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.write(b"5\r\nhello\r\nZZ\r\n")
        elif b"empty" in body:
            self.send_response(204)
            self.end_headers()
        else:
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
        self.close_connection = True


mock = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
threading.Thread(target=mock.serve_forever, daemon=True).start()
proxy = subprocess.Popen(
    [sys.executable, str(ROOT / "bin/ai-proxy"), "--upstream-override",
     f"anthropic=http://127.0.0.1:{mock.server_address[1]}"],
    env={**os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_PROXY_KEY_ANTHROPIC_API_KEY": "REAL"},
    text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)


def raw(headers="", body=b"", path="/anthropic/v1/messages", token=CAP):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
        s.sendall(f"POST {path} HTTP/1.1\r\nHost: x\r\nx-api-key: {token}\r\n{headers}\r\n".encode("latin-1") + body)
        answer = b""
        while True:
            data = s.recv(65536)
            if not data:
                return answer
            answer += data


def status(*args, **kwargs):
    answer = raw(*args, **kwargs)
    assert answer.startswith(b"HTTP/1.1 "), answer
    return int(answer.split()[1])


try:
    port = json.loads(proxy.stdout.readline())["port"]

    assert status("Content-Length: 2\r\n", b"{}") == 200
    assert status("Transfer-Encoding: chunked\r\n", b"2\r\n{}\r\n3;x=y\r\nabc\r\n0\r\nT: 1\r\n\r\n") == 200
    assert received[-1][2] == b"{}abc"

    # Headers that can replace the checked path, host or method stay here.
    tricks = ["X-Original-URL", "X-Rewrite-URL", "X-Forwarded-Host", "X-Forwarded-Prefix", "Forwarded",
              "X_HTTP_Method_Override", "X-HTTP-Method-Override", "Expect"]
    assert status("".join(f"{t}: /v1/files\r\n" for t in tricks) +
                  "Connection: X-Hop-One\r\nConnection: X-Hop-Two\r\nX-Hop-One: 1\r\nX-Hop-Two: 2\r\n" +
                  "Content-Length: 2\r\n", b"{}") == 200
    assert not ({t.lower() for t in tricks} | {"x-hop-one", "x-hop-two"}) & received[-1][1], received[-1]

    count = len(received)
    for headers, body, expected in (
        ("Content-Length: x\r\n", b"", 400),
        ("Content-Length: -1\r\n", b"", 400),
        ("Content-Length: 2\r\nContent-Length: 3\r\n", b"{}", 400),
        ("Content-Length: 2\r\nTransfer-Encoding: chunked\r\n", b"0\r\n\r\n", 400),
        ("Transfer-Encoding: gzip, chunked\r\n", b"0\r\n\r\n", 400),
        ("Transfer-Encoding: chunked\r\n", b"-1\r\n", 400),
        ("Transfer-Encoding: chunked\r\n", b"0x2\r\n{}\r\n0\r\n\r\n", 400),
        ("Transfer-Encoding: chunked\r\n", b"fffffffffffff\r\n", 413),
        ("Content-Length: 1000000000000\r\n", b"", 413),
    ):
        assert status(headers, body) == expected, (headers, body)
    assert status(token="\xe9") == 401
    assert status(path="http://[") == 400
    for path in ("/anthropic/v1/%252e%252e/files", "/anthropic/v1/messages%00", "/anthropic/v1/messages%0a",
                 "/anthropic/v1/..;x/messages", "/anthropic/v1/messages%3bfoo",
                 "/anthropic/v1/messages%3fx=1", "/anthropic/v1/messages%23frag"):
        assert status(path=path) == 403, path
    assert len(received) == count, "A rejected request reached the API"

    # A failure in the middle of an answer must not add a second answer to its body.
    answer = raw("Content-Length: 3\r\n", b"cut")
    assert answer.count(b"HTTP/1.1") == 1 and not answer.endswith(b"0\r\n\r\n"), answer
    answer = raw("Content-Length: 5\r\n", b"empty")
    assert b" 204 " in answer and b"chunked" not in answer and answer.endswith(b"\r\n\r\n"), answer

    # Idle connections beyond the limit are closed instead of starting more threads.
    idle = [socket.create_connection(("127.0.0.1", port), timeout=10) for _ in range(80)]
    idle[-1].settimeout(5)
    try:
        assert idle[-1].recv(1) == b""
    except ConnectionResetError:
        pass
    for s in idle:
        s.close()
    assert proxy.poll() is None
finally:
    proxy.terminate()
    proxy.wait(timeout=5)

# An error after the thread has started must stay that error, and must free the connection only once.
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("ai_proxy", str(ROOT / "bin/ai-proxy"))
module = importlib.util.module_from_spec(importlib.util.spec_from_loader("ai_proxy", loader))
sys.modules["ai_proxy"] = module
loader.exec_module(module)
server = module.ProxyServer(("127.0.0.1", 0), CAP, {}, {}, {}, [])
start_thread = threading.Thread.start


def interrupted_start(thread):
    start_thread(thread)
    thread.join()
    raise SystemExit(0)


def refused_start(thread):
    raise RuntimeError("can't start new thread")


for start, error in ((interrupted_start, SystemExit), (refused_start, RuntimeError)) * module.MAX_CONNECTIONS:
    client, request = socket.socketpair()
    client.close()
    threading.Thread.start = start
    try:
        server.process_request(request, ("127.0.0.1", 1))
        raise AssertionError("no error")
    except (SystemExit, RuntimeError, ValueError) as exc:
        assert type(exc) is error, repr(exc)
    finally:
        threading.Thread.start = start_thread
        request.close()
client, request = socket.socketpair()
server.process_request(request, ("127.0.0.1", 1))  # all connections are free again
client.settimeout(5)
client.sendall(b"GET /_health HTTP/1.1\r\n\r\n")
with client.makefile("rb") as answer:
    assert b" 401 " in answer.read()
client.close()
# A client that is gone before accept() does not block the main thread.
began = time.monotonic()
server._handle_request_noblock()
assert time.monotonic() - began < 5
server.server_close()

# SIGTERM in the middle of traffic always ends the proxy: it must not stay with the keys loaded.
for attempt in range(12):
    proxy = subprocess.Popen(
        [sys.executable, str(ROOT / "bin/ai-proxy"), "--upstream-override",
         f"anthropic=http://127.0.0.1:{mock.server_address[1]}"],
        env={**os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_PROXY_KEY_ANTHROPIC_API_KEY": "REAL"},
        text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    port = json.loads(proxy.stdout.readline())["port"]
    stop = threading.Event()
    answered = []

    def traffic(path):
        while not stop.is_set():
            try:
                answered.append(status("Content-Length: 2\r\n", b"{}", path))
            except (OSError, AssertionError):
                pass  # refused or cut off: the proxy is stopping

    # Not more than the listen queue holds. Refused requests are fast, so most of the time a thread starts.
    clients = [threading.Thread(target=traffic, args=(path,), daemon=True)
               for path in ("/anthropic/v1/messages", *["/nothing/here"] * 4)]
    try:
        for client in clients:
            client.start()
        deadline = time.monotonic() + 10
        while not (len(answered) >= 20 and 200 in answered) and time.monotonic() < deadline:
            time.sleep(0.001)
        assert 200 in answered, answered
        time.sleep(attempt * 0.0007)
        for _ in range(1 + attempt % 2):  # the shell and --stop-with-pid can both send it
            proxy.terminate()
        try:
            # A second SIGTERM can also hit Python while it is already exiting.
            assert proxy.wait(timeout=5) in (0, -signal.SIGTERM), proxy.returncode
        except subprocess.TimeoutExpired:
            raise AssertionError(f"alive after SIGTERM during traffic, attempt {attempt}") from None
        assert "Traceback" not in proxy.stderr.read()
    finally:
        stop.set()
        proxy.kill()
        for client in clients:
            client.join(timeout=10)
mock.shutdown()

# A closed terminal window skips the cleanup of the session. The proxy must not outlive it with the keys.
shell = subprocess.Popen(["/bin/sleep", "60"])
gone = subprocess.Popen(["/usr/bin/true"])
gone.wait()
for owner in (shell, gone):
    proxy = subprocess.Popen(
        [sys.executable, str(ROOT / "bin/ai-proxy"), "--stop-with-pid", str(owner.pid)], stdout=subprocess.PIPE,
        env={**os.environ, "USER": "", "AI_PROXY_CAP_TOKEN": CAP, "AI_PROXY_KEY_ANTHROPIC_API_KEY": "REAL"})
    try:
        assert proxy.stdout.readline()
        if owner is shell:
            try:
                proxy.wait(timeout=1)
                raise AssertionError("stopped while its terminal was open")
            except subprocess.TimeoutExpired:
                pass
            shell.kill()
            shell.wait()
        proxy.wait(timeout=5)
    finally:
        proxy.kill()
        shell.kill() if owner is gone else None
print("PASS: malformed, oversized and path-rewriting requests are refused; broken streams stay broken")
