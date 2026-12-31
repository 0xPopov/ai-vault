#!/usr/bin/env python3
"""--github and --service in ai-proxy: opt-in, pinned URL, default-deny. Uses a local fake API."""
import base64
import http.client
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
CAP = "ai_cap_test_token_0123456789abcdef"
received = []


class Upstream(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        headers = {k.lower(): ",".join(self.headers.get_all(k)) for k in self.headers}
        received.append((self.command, self.path, headers, body))
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"[]")

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = answer


mock = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
threading.Thread(target=mock.serve_forever, daemon=True).start()
tmp = tempfile.TemporaryDirectory()
services_file = Path(tmp.name) / "services.json"
KEYS = {
    "ANTHROPIC_API_KEY": "REAL-anthropic",
    "AI_VAULT_SERVICE_GITHUB": "REAL-github",
    "AI_VAULT_SERVICE_MY_API": "REAL-my-api",
    "AI_VAULT_SERVICE_GIT": "REAL-git",
}
base_env = {k: v for k, v in os.environ.items()
            if not k.endswith(("_API_KEY", "GITHUB_TOKEN")) and not k.startswith("AI_VAULT_SERVICE_")}
# An empty USER keeps the real Keychain out.
base_env.update(AI_PROXY_CAP_TOKEN=CAP, USER="", AI_VAULT_SERVICES=str(services_file))


def start(*args, keys=KEYS):
    command = [sys.executable, str(ROOT / "bin/ai-proxy"), *args]
    for name in ("anthropic", "github", "my-api", "git"):
        command += ["--upstream-override", f"{name}=http://127.0.0.1:{mock.server_address[1]}"]
    return subprocess.Popen(command, env={**base_env, **keys}, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def rejected(*args, message, keys=KEYS):
    out, err = (process := start(*args, keys=keys)).communicate(timeout=5)
    assert process.returncode == 1 and message in err and not out, (args, process.returncode, out, err)
    assert "REAL" not in err, err


class Session:
    def __init__(self, *args, keys=KEYS):
        self.process = start(*args, keys=keys)

    def __enter__(self):
        info = json.loads(self.process.stdout.readline())
        self.providers, self.port = info["providers"], info["port"]
        return self

    def __exit__(self, *exc):
        self.process.terminate()
        self.process.communicate(timeout=5)

    def request(self, method, path, token=CAP, headers=None, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        connection.request(method, path, body, {"Authorization": f"Bearer {token}", **(headers or {})})
        response = connection.getresponse()
        data = response.read()
        connection.close()
        return response.status, data


good = {"url": "https://api.example.com/v1/acct/42/", "allow": ["GET /things/*", "POST /things", "GET /list/"]}
services_file.write_text(json.dumps({
    "my-api": {**good, "header": "X-Auth-Token"},
    "git": {"url": "https://git.example.com/o/r.git", "allow": ["GET /info/refs"], "basic_user": "bot"},
    "broken": {"url": "https://api.example.com"},
}))

# Opt-in: stored keys and definitions enable nothing by themselves.
with Session() as s:
    assert s.providers == ["anthropic"], s.providers
    assert s.request("GET", "/github/issues")[0] == s.request("GET", "/my-api/things/1")[0] == 403

with Session("--github", "octo/demo.app") as s:
    assert s.providers == ["anthropic", "github"], s.providers
    for path in ("/issues", "/issues/12", "/issues/12/comments", "/pulls/3/files", "/actions/runs/9/jobs"):
        assert s.request("GET", f"/github{path}?per_page=5&page=2")[0] == 200, path
        assert received[-1][:2] == ("GET", f"/repos/octo/demo.app{path}?per_page=5&page=2"), received[-1]
    assert received[-1][2]["authorization"] == "Bearer REAL-github"
    count = len(received)
    assert s.request("GET", "/github/issues", token="wrong")[0] == 401
    for method in ("POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"):
        assert s.request(method, "/github/issues/12/comments")[0] == 403, method
    for path in ("", "/", "/graphql", "/repos/octo/other/issues", "/issues/", "/issues/12/lock", "//issues",
                 "/issues/../../other/issues", "/issues/%2e%2e/%2E%2E/other", "/issues%2f12", "/issues/1%5c2",
                 "/contents/README.md", "/actions/secrets", "/actions/runs/9/logs", "/pulls/3/merge"):
        assert s.request("GET", f"/github{path}")[0] == 403, path
    assert len(received) == count, "A denied request reached the API"

with Session("--no-ai-keys", "--service", "my-api", "--service", "git") as s:
    assert s.providers == ["git", "my-api"], s.providers
    assert s.request("GET", "/my-api/things/a%20b", headers={"x-auth-token": "guest", "X-Method-Override": "PUT",
                     "X-HTTP-Method-Override": "DELETE", "X-HTTP-Method": "DELETE"})[0] == 200
    method, path, headers, _ = received[-1]
    assert (method, path) == ("GET", "/v1/acct/42/things/a%20b"), received[-1]
    assert headers["x-auth-token"] == "REAL-my-api" and "authorization" not in headers, headers
    assert CAP not in str(headers) and "override" not in str(headers) and "x-http-method" not in headers, headers
    assert s.request("POST", "/my-api/things", body=b'{"a":1}')[0] == 200
    assert received[-1][3] == b'{"a":1}'
    assert s.request("GET", "/my-api/list/?key=item-1&page=2")[0] == 200
    assert received[-1][:2] == ("GET", "/v1/acct/42/list/?key=item-1&page=2"), received[-1]
    assert s.request("GET", f"/my-api/list/?key={CAP}&page=2")[0] == 200
    assert received[-1][:2] == ("GET", "/v1/acct/42/list/?page=2"), received[-1]
    assert s.request("GET", "/git/info/refs?service=git-upload-pack")[0] == 200
    assert received[-1][2]["authorization"] == "Basic " + base64.b64encode(b"bot:REAL-git").decode()
    count = len(received)
    for method, path in (("GET", "/things"), ("GET", "/things/1/2"), ("DELETE", "/things/1"), ("GET", "/list")):
        status, body = s.request(method, f"/my-api{path}")
        assert status == 403 and b"allowed" in body and b"REAL" not in body, (method, path, status, body)
    assert s.request("POST", "/anthropic/v1/messages")[0] == 403
    assert len(received) == count, "A denied request reached the API"

# Malformed --keys-stdin payloads fail cleanly without Python tracebacks.
for bad_stdin in ("[]", "{}"):
    p = subprocess.Popen([sys.executable, str(ROOT / "bin/ai-proxy"), "--no-ai-keys", "--keys-stdin",
                          "--service", "my-api"], env=base_env, text=True,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    out, err = p.communicate(bad_stdin, timeout=5)
    assert p.returncode == 1 and "Traceback" not in err and "[ai-proxy] Error:" in err, (bad_stdin, p.returncode, err)

# An unusable key must not come back to the guest inside an error message.
with Session("--github", "octo/demo", keys={"AI_VAULT_SERVICE_GITHUB": "REAL\nkey"}) as s:
    status, body = s.request("GET", "/github/issues")
    assert status == 502 and b"REAL" not in body, (status, body)

for repo in ("demo", "octo/", "octo/..", "octo/demo/issues", "octo/demo?x=1", "../octo/demo", "octo/demo\n"):
    rejected("--github", repo, message="owner/repo")
rejected("--github", "octo/demo", message="ai-keys set github", keys={"GITHUB_TOKEN": "REAL-broad-token"})
rejected("--service", "missing", message="'missing' is not in")
rejected("--service", "github", message="--github owner/repo")
rejected("--service", "broken", message="needs url and allow")

# key_command: the key comes from a program on the host, never from Keychain or the environment as well.
def command(code):
    return [sys.executable, "-c", code]


def with_command(value, name="my-api"):
    services_file.write_text(json.dumps({name: {**(good if name != "github" else {}), "key_command": value}}))


with_command(command("import os; print('REAL-manager' if os.getcwd() == os.path.expanduser('~') else '')"))
with Session("--service", "my-api") as s:
    assert s.request("GET", "/my-api/things/1")[0] == 200
    assert received[-1][2]["authorization"] == "Bearer REAL-manager"
with_command(["printf", "%s", "$HOME;id"])  # Not run by a shell.
process = start("--print-service-keys", "--service", "my-api")
assert process.communicate(timeout=5) == ('{"my-api": "$HOME;id"}\n', ""), "arguments were changed"
for code, message in (("print('REAL'); exit(3)", "exit 3"), ("print()", "only the key"),
                      ("print('REAL\\nREAL')", "only the key"), ("print('REAL\u00e9')", "only the key")):
    with_command(command(code))
    rejected("--service", "my-api", message=message)
with_command(["/no/such/program"])
rejected("--service", "my-api", message="No such file")
with_command(command("print('REAL-manager')"), "github")
with Session("--github", "octo/demo") as s:
    assert s.request("GET", "/github/issues")[0] == 200 and s.request("GET", "/github/contents/a")[0] == 403
    assert received[-1][2]["authorization"] == "Bearer REAL-manager"
services_file.write_text(json.dumps({"github": {"url": "https://example.com", "allow": ["GET /a"]}}))
rejected("--github", "octo/demo", message="only key_command")

for change in ({"url": "http://api.example.com"}, {"url": "https://user:REAL@api.example.com"},
               {"url": "https://api.example.com/?a=1"}, {"url": "https://api.example.com/a/../b"},
               {"url": "https://"}, {"url": "https://api.example.com:x"}, {"url": 1}, {"allow": []},
               {"allow": "GET /a"}, {"allow": ["/a"]}, {"allow": ["get /a"]}, {"allow": ["* /a"]},
               {"allow": ["GET a"]}, {"allow": ["GET /"]}, {"allow": ["GET /a/**"]}, {"allow": ["GET /a*"]},
               {"allow": ["GET /a/../b"]}, {"allow": ["GET /a?b=1"]}, {"allow": ["GET /.*"]}, {"allow": [1]},
               {"header": "Bad Header"}, {"prefix": "a\nb"}, {"alow": []},
               {"basic_user": "bot", "header": "X-Key"}, {"key_command": []}, {"key_command": "op read x"},
               {"key_command": ["op", 1]}, {"key_command": ["op", "a\nb"]}):
    services_file.write_text(json.dumps({"my-api": {**good, **change}}))
    rejected("--service", "my-api", message="service 'my-api'")
services_file.write_text(json.dumps({"openai": good, "Bad": good}))
rejected("--service", "openai", message="reserved")
rejected("--service", "Bad", message="invalid")
services_file.write_text("{")
rejected("--service", "my-api", message="Error")
services_file.unlink()
rejected("--service", "my-api", message="No such file")

# The shipped examples must stay valid.
services_file.write_text((ROOT / "config/services.example.json").read_text())
for name in json.loads(services_file.read_text()):
    process = start("--print-service-keys", "--service", name, keys={"AI_VAULT_SERVICE_" + name.upper().replace("-", "_"): "x"})
    assert process.communicate(timeout=5) == (json.dumps({name: "x"}) + "\n", "") and process.returncode == 0, name
tmp.cleanup()
print("PASS: services are opt-in, pinned to their URL and limited to the listed requests")
