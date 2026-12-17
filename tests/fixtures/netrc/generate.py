"""Netrc reference vectors: Python `netrc` and curl --netrc-file.

Run from the repo root:  uv run python tests/fixtures/netrc/generate.py
Writes tests/fixtures/netrc/vectors.json. Loopback only: curl talks to a
local server that echoes the Authorization header it received.
"""
import base64
import http.server
import json
import netrc
import os
import pathlib
import subprocess
import sys
import tempfile
import threading

HOST = "127.0.0.1"

# (name, netrc text with {h} for the host)
CASES = [
    ("hash-inside-password", "machine {h} login bob password pa#ss\n"),
    ("hash-starts-password", "machine {h} login bob password #abc\n"),
    ("hash-inside-login", "machine {h} login b#ob password secret\n"),
    ("comment-line", "# a comment\nmachine {h} login bob password secret\n"),
    ("indented-comment-line", "   # a comment\nmachine {h} login bob password secret\n"),
    ("trailing-comment", "machine {h} login bob password secret # note\n"),
    ("trailing-comment-glued", "machine {h} login bob password secret #note\n"),
    ("quoted-password-space", 'machine {h} login bob password "pa ss"\n'),
    ("quoted-password-hash", 'machine {h} login bob password "pa # ss"\n'),
    ("quoted-password-escaped-quote", 'machine {h} login bob password "pa\\"ss"\n'),
    ("quoted-login", 'machine {h} login "bob smith" password secret\n'),
    ("multi-line-entry", "machine {h}\n  login bob\n  password secret\n"),
    ("tabs", "machine\t{h}\tlogin\tbob\tpassword\tsecret\n"),
    ("account-ignored", "machine {h} login bob account acct password secret\n"),
    ("other-machine-first",
     "machine other.test login eve password evil\nmachine {h} login bob password secret\n"),
    ("default-fallback", "machine other.test login eve password evil\ndefault login anon password guest\n"),
    ("macdef-skipped",
     "macdef init\ncd /pub\nmachine evil login eve password evil\n\nmachine {h} login bob password secret\n"),
    ("unquoted-backslash", "machine {h} login bob password pa\\ss\n"),
    ("quoted-backslash-n", 'machine {h} login bob password "a\\nb"\n'),
    ("quoted-backslash-backslash", 'machine {h} login bob password "a\\\\b"\n'),
    ("commented-out-machine",
     "#machine {h} login eve password evil\nmachine {h} login bob password secret\n"),
]

# Where the two differ, cl-stack-http follows this reference:
FOLLOW = {
    # a value position takes the next token as is: no silent empty password
    "hash-starts-password": "python",
    # unquoted tokens are literal (DOMAIN\\user logins)
    "unquoted-backslash": "curl",
    # quoted tokens: curl's escapes (\\n \\r \\t \\" \\\\)
    "quoted-backslash-n": "curl",
    # a "#" token in keyword position comments out the rest of the line;
    # Python 3.13 fails the whole file here
    "commented-out-machine": "curl",
}


class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = (self.headers.get("Authorization") or "").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def python_ref(path):
    try:
        got = netrc.netrc(path).authenticators(HOST)
    except netrc.NetrcParseError as e:
        return {"error": str(e.msg)}
    if got is None:
        return None
    login, _account, password = got
    return {"login": login, "password": password}


def curl_ref(path, port):
    out = subprocess.run(
        ["curl", "-s", "--netrc-file", path, f"http://{HOST}:{port}/"],
        capture_output=True, text=True, check=False)
    if out.returncode != 0:
        return {"error": f"curl exit {out.returncode}"}
    auth = out.stdout
    if not auth.startswith("Basic "):
        return None
    login, _, password = base64.b64decode(auth[6:]).decode().partition(":")
    return {"login": login, "password": password}


def main():
    here = pathlib.Path(__file__).resolve().parent
    server = http.server.HTTPServer((HOST, 0), Echo)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    curl_version = subprocess.run(["curl", "--version"], capture_output=True,
                                  text=True).stdout.splitlines()[0]
    vectors = []
    with tempfile.TemporaryDirectory() as tmp:
        for name, text in CASES:
            path = os.path.join(tmp, name)
            with open(path, "w") as f:
                f.write(text.format(h=HOST))
            os.chmod(path, 0o600)
            vectors.append({"name": name,
                            "netrc": text.format(h=HOST),
                            "host": HOST,
                            "python": python_ref(path),
                            "curl": curl_ref(path, port)})
            v = vectors[-1]
            v["follow"] = FOLLOW.get(name, "both")
            v["expected"] = v["python"] if v["follow"] == "both" else v[v["follow"]]
            assert v["follow"] != "both" or v["python"] == v["curl"], name
    server.shutdown()
    doc = {"generator": "tests/fixtures/netrc/generate.py",
           "python": sys.version.split()[0],
           "curl": curl_version,
           "vectors": vectors}
    (here / "vectors.json").write_text(json.dumps(doc, indent=1) + "\n")
    agree = sum(1 for v in vectors if v["python"] == v["curl"])
    print(f"{agree} of {len(vectors)} agree")
    for v in vectors:
        if v["python"] != v["curl"]:
            print(v["name"], "python:", v["python"], "curl:", v["curl"])


if __name__ == "__main__":
    main()
