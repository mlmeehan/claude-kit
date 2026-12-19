"""A pretend S3 service for tests/batch/bucket.sh: one bucket, addressed by path, its objects files under a folder.
Every request must be signed by KEY/SECRET, worked out here on its own from what arrived, not with the plugin's code.

  python3 s3_server.py DIR KEY SECRET [PAGE]     prints its port; PAGE objects a list page (2)

DIR/answer, when there, is the status every request gets instead, with S3's error text quoting the key, as S3 does.
DIR/slow, when there, is how many seconds each request waits first. DIR/log has a line a request: the method, the path and the status.
"""
import hashlib
import hmac
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qsl, unquote, urlsplit
from xml.sax.saxutils import escape

DIR, KEY, SECRET = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
PAGE = int(sys.argv[4]) if len(sys.argv) > 4 else 2
BUCKET = "/records"


class S3(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except OSError:
            pass  # the client gave up waiting

    def reply(self, status, body=b"", **headers):
        with open(DIR / "log", "a") as f:
            f.write(f"{self.command} {self.path} {status}\n")
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, code):
        self.reply(status, f"<Error><Code>{code}</Code><AWSAccessKeyId>{KEY}</AWSAccessKeyId></Error>".encode(), Location="http://127.0.0.1:9/elsewhere")

    def signed(self, body):
        scheme, _, rest = self.headers.get("Authorization", "").partition(" ")
        a = dict(x.strip().split("=", 1) for x in rest.split(","))
        key, day, region, service, end = a["Credential"].split("/")
        names = a["SignedHeaders"].split(";")
        sha = hashlib.sha256(body).hexdigest()
        path, _, query = self.path.partition("?")
        lines = [self.command, path, "&".join(sorted(query.split("&"))) if query else ""]
        lines += [n + ":" + self.headers[n].strip() for n in names] + ["", a["SignedHeaders"], sha]
        text = "\n".join([scheme, self.headers["x-amz-date"], f"{day}/{region}/{service}/{end}", hashlib.sha256("\n".join(lines).encode()).hexdigest()])
        k = b"AWS4" + SECRET.encode()
        for x in (day, region, service, end, text):
            k = hmac.new(k, x.encode(), hashlib.sha256).digest()
        return key == KEY and "host" in names and self.headers["x-amz-content-sha256"] == sha and k.hex() == a["Signature"]

    def handle_one(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if (DIR / "slow").is_file():
            time.sleep(float((DIR / "slow").read_text()))
        if (DIR / "answer").is_file():
            return self.error(int((DIR / "answer").read_text()), "SlowDown")
        try:
            ok = self.signed(body)
        except (KeyError, ValueError, AttributeError):
            ok = False
        if not ok:
            return self.error(403, "SignatureDoesNotMatch")
        u = urlsplit(self.path)
        objects = DIR / "objects"
        if u.path == BUCKET:
            q = dict(parse_qsl(u.query))
            keys = sorted(k for k in (unquote(p.name) for p in objects.iterdir()) if k.startswith(q["prefix"]))
            start = int(q.get("continuation-token", "0"))
            rows = "".join(f"<Contents><Key>{escape(k)}</Key><ETag>&quot;{hashlib.md5(self.file(k).read_bytes()).hexdigest()}&quot;</ETag></Contents>" for k in keys[start:start + PAGE])
            more = start + PAGE < len(keys)
            token = f"<NextContinuationToken>{start + PAGE}</NextContinuationToken>" if more else ""
            return self.reply(200, f'<?xml version="1.0"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>{str(more).lower()}</IsTruncated>{token}{rows}</ListBucketResult>'.encode())
        f = self.file(unquote(u.path[len(BUCKET) + 1:]))
        if self.command == "PUT":
            f.write_bytes(body)
            return self.reply(200)
        return self.reply(200, f.read_bytes()) if f.is_file() else self.error(404, "NoSuchKey")

    @staticmethod
    def file(key):
        return DIR / "objects" / key.replace("%", "%25").replace("/", "%2F")

    do_GET = do_PUT = handle_one


(DIR / "objects").mkdir(parents=True, exist_ok=True)
server = ThreadingHTTPServer(("127.0.0.1", 0), S3)
print(server.server_port, flush=True)
server.serve_forever()
