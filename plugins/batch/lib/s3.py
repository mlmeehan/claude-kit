"""A small S3 client for bin/batch-bucket: put, get and list in one bucket of any S3 service, addressed by path, signed
with AWS Signature Version 4, in the standard library alone.

  Bucket(url, bucket, region, keys)   keys() gives (key id, secret, session token or ""), asked once, at the first call
    .put(key, data)   .get(key)       a failure raises Refused (the service answered) or Unreachable (it didn't)
    .list(prefix)                     yields (key, etag)

No message here holds a credential, nor the service's own error text, which can repeat the key id and what was signed:
only the HTTP status and S3's error code. A redirect is never followed, since it would carry the signature elsewhere.
"""
import hashlib
import hmac
import http.client
import re
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

TIMEOUT_S = 10
MAX_BYTES = 32 * 1024 * 1024
MAX_PAGES = 1000  # a service that repeats itself must not be read for ever


class Refused(Exception):
    def __init__(self, status, code=""):
        super().__init__(f"HTTP {status}{f' {code}' if code else ''}")
        self.status = status


class Unreachable(Exception):
    pass


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


def quote(s, safe=""):
    return urllib.parse.quote(s, safe=safe + "-_.~")


def sign(method, host, path, query, headers, payload_sha, when, region, keys):
    """The headers to send, Authorization included. path is encoded already; query is (name, value) pairs."""
    key_id, secret, token = keys
    at = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(when))
    send = {**headers, "x-amz-content-sha256": payload_sha, "x-amz-date": at, **({"x-amz-security-token": token} if token else {})}
    signed = {"host": host, **{k.lower(): " ".join(v.split()) for k, v in send.items()}}
    names = ";".join(sorted(signed))
    canonical = "\n".join([method, path, query_string(query), *(f"{k}:{signed[k]}" for k in sorted(signed)), "", names, payload_sha])
    scope = f"{at[:8]}/{region}/s3/aws4_request"
    text = "\n".join(["AWS4-HMAC-SHA256", at, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    k = ("AWS4" + secret).encode()
    for part in scope.split("/"):
        k = hmac.new(k, part.encode(), hashlib.sha256).digest()
    mac = hmac.new(k, text.encode(), hashlib.sha256).hexdigest()
    return {**send, "Authorization": f"AWS4-HMAC-SHA256 Credential={key_id}/{scope}, SignedHeaders={names}, Signature={mac}"}


def query_string(query):
    return "&".join(f"{a}={b}" for a, b in sorted((quote(k), quote(v)) for k, v in query))


class Bucket:
    def __init__(self, url, bucket, region, keys, timeout=TIMEOUT_S):
        u = urllib.parse.urlsplit(url)
        if u.scheme not in ("http", "https") or not u.hostname or u.username or u.password or u.query or u.fragment:
            raise ValueError("not a plain http(s) address")
        self.base, self.host = f"{u.scheme}://{u.netloc}", u.netloc
        self.path = f"{u.path.rstrip('/')}/{quote(bucket)}"
        self.region, self._ask, self._keys = region, keys, None
        self.timeout = timeout
        self._open = urllib.request.build_opener(_NoRedirect).open

    def _call(self, method, key="", query=(), data=b""):
        if self._keys is None:
            self._keys = self._ask()
        path = f"{self.path}/{quote(key, '/')}" if key else self.path
        headers = {"Content-Type": "application/json"} if method == "PUT" else {}
        headers = sign(method, self.host, path, query, headers, hashlib.sha256(data).hexdigest(), time.time(), self.region, self._keys)
        req = urllib.request.Request(self.base + path + (f"?{query_string(query)}" if query else ""), data=data if method == "PUT" else None,
                                     headers={**headers, "Host": self.host}, method=method)
        try:
            with self._open(req, timeout=self.timeout) as r:
                body = r.read(MAX_BYTES + 1)
        except urllib.error.HTTPError as e:
            try:
                m = re.search(rb"<Code>([A-Za-z0-9]{1,64})</Code>", e.read(4096))
            except (OSError, http.client.HTTPException):
                m = None
            raise Refused(e.code, m.group(1).decode() if m else "") from None
        except urllib.error.URLError as e:
            raise Unreachable(str(e.reason)[:200]) from None
        except (OSError, http.client.HTTPException) as e:
            raise Unreachable(type(e).__name__) from None
        if len(body) > MAX_BYTES:
            raise Unreachable("an answer over 32 MB")
        return body

    def put(self, key, data):
        self._call("PUT", key, data=data)

    def get(self, key):
        return self._call("GET", key)

    def list(self, prefix):
        more = ()
        for _ in range(MAX_PAGES):
            try:
                root = ET.fromstring(self._call("GET", query=(("list-type", "2"), ("prefix", prefix), *more)))
            except ET.ParseError:
                raise Unreachable("a list that isn't S3's") from None
            ns = root.tag[: root.tag.index("}") + 1] if root.tag.startswith("{") else ""
            for c in root.iter(f"{ns}Contents"):
                yield c.findtext(f"{ns}Key") or "", (c.findtext(f"{ns}ETag") or "").strip('"')
            token = root.findtext(f"{ns}NextContinuationToken")
            if root.findtext(f"{ns}IsTruncated") != "true" or not token:
                return
            more = (("continuation-token", token),)
        raise Unreachable(f"a list of over {MAX_PAGES} pages")
