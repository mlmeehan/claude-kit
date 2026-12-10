#!/usr/bin/env python3
"""Prints an installation token of the batch's GitHub App, for batch-gh (the runbook, The batch
App), so the workflow's GitHub calls spend the App's rate limit and not the owner's.

  app_token.py          prints the token, minting one when the cached one has under 10 minutes left: batch-gh's,
                        which hands it only to gh (bin/batch-app runs nothing but --check)
  batch-app --check     prints the App's login and the token's remaining rate limit, never the token

Settings come from the file BATCH_APP_ENV (.claude/batch.env) names, written when the App is set up (the runbook, The batch App):
  BATCH_APP_ID               the App's id
  BATCH_APP_SLUG             its slug: it comments as <slug>[bot]
  BATCH_APP_INSTALLATION_ID  its installation on this repository
  BATCH_APP_KEY_FILE         its private key, mode 0600; or
  BATCH_APP_KEY_OP           a 1Password reference to it (op read), with OP_SERVICE_ACCOUNT_TOKEN set, or stored in
                             the macOS keychain under the service BATCH_APP_OP_KEYCHAIN names

The token is cached in the state folder, mode 0600, until 10 minutes before it expires (GitHub gives an hour). The key
goes to openssl over stdin; neither it nor the token ever goes on a command line.

Exits 0, 1 when no App is set up (batch-gh then runs as the owner's login), 2 when one is set up but no token could
be made: batch-gh then refuses rather than spend the owner's quota.
"""
import base64
import shutil
import calendar
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import STATE, setting  # noqa: E402



def fail(code, why):
    sys.stderr.write(f"app_token: {why}\n")
    sys.exit(code)


def app_settings():
    env = Path(setting("BATCH_APP_ENV"))
    if not setting("BATCH_APP_ENV") or not env.is_file():
        fail(1, "no batch App set up")
    out = {}
    for line in env.read_text().splitlines():
        k, _, v = line.partition("=")
        if k.strip() and not k.startswith("#"):
            out[k.strip()] = v.strip().strip('"')
    for k in ("BATCH_APP_ID", "BATCH_APP_INSTALLATION_ID"):
        if not out.get(k):
            fail(2, f"{env} sets no {k}")
    return out


def private_key(s):
    if s.get("BATCH_APP_KEY_FILE"):
        p = Path(os.path.expanduser(s["BATCH_APP_KEY_FILE"]))
        if p.stat().st_mode & 0o077:
            fail(2, f"{p} is readable by others: chmod 600 it")
        return p.read_text()
    if s.get("BATCH_APP_KEY_OP"):
        env = dict(os.environ)
        keychain = s.get("BATCH_APP_OP_KEYCHAIN")
        if not env.get("OP_SERVICE_ACCOUNT_TOKEN") and keychain and shutil.which("security"):
            t = subprocess.run(["security", "find-generic-password", "-s", keychain, "-w"], capture_output=True, text=True)
            if t.returncode == 0:
                env["OP_SERVICE_ACCOUNT_TOKEN"] = t.stdout.strip()
        r = subprocess.run(["op", "read", s["BATCH_APP_KEY_OP"]], capture_output=True, text=True, env=env)
        if r.returncode != 0:
            fail(2, f"op read failed: {r.stderr.strip()[:200]}")
        return r.stdout
    fail(2, "the App env sets neither BATCH_APP_KEY_FILE nor BATCH_APP_KEY_OP")


def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def jwt(app_id, pem):
    now = int(time.time())
    signing = f"{b64url(json.dumps({'alg': 'RS256', 'typ': 'JWT'}).encode())}.{b64url(json.dumps({'iat': now - 60, 'exp': now + 540, 'iss': str(app_id)}).encode())}"
    with tempfile.NamedTemporaryFile() as f:
        f.write(signing.encode())
        f.flush()
        sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "/dev/stdin", f.name], input=pem.encode(), capture_output=True)
    if sig.returncode != 0:
        fail(2, "openssl couldn't sign with the App's key")
    return f"{signing}.{b64url(sig.stdout)}"


def api(method, path, bearer):
    r = subprocess.run(
        ["curl", "-sS", "--max-time", "30", "-X", method, "-H", "@-", "-w", "\n%{http_code}", f"https://api.github.com{path}"],
        input=f"Accept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\nAuthorization: Bearer {bearer}\n",
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        fail(2, f"curl {path}: {r.stderr.strip()[:200]}")
    body, _, code = r.stdout.rpartition("\n")
    return int(code), body


def token():
    cache = STATE / "app-token.json"
    try:
        c = json.loads(cache.read_text())
        if c["expires"] - time.time() > 600:
            return c["token"]
    except (OSError, ValueError, KeyError):
        pass
    s = app_settings()
    code, body = api("POST", f"/app/installations/{s['BATCH_APP_INSTALLATION_ID']}/access_tokens", jwt(s["BATCH_APP_ID"], private_key(s)))
    if code != 201:
        fail(2, f"GitHub refused a token: HTTP {code} {body[:200]}")
    t = json.loads(body)
    expires = calendar.timegm(time.strptime(t["expires_at"], "%Y-%m-%dT%H:%M:%SZ"))
    STATE.mkdir(parents=True, exist_ok=True)
    fd = os.open(cache.with_suffix(".new"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"token": t["token"], "expires": expires}, f)
    os.replace(cache.with_suffix(".new"), cache)
    return t["token"]


def main():
    t = token()
    if sys.argv[1:] == ["--check"]:
        code, body = api("GET", "/rate_limit", t)
        core = json.loads(body)["resources"]["core"] if code == 200 else {}
        s = app_settings()
        print(f"batch App {s.get('BATCH_APP_SLUG') or s['BATCH_APP_ID']}, installation {s['BATCH_APP_INSTALLATION_ID']}: {core.get('remaining', '?')} of {core.get('limit', '?')} calls left this hour")
        return
    print(t)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:  # noqa: BLE001 - an App set up but broken must never read as "no App" (exit 1)
        fail(2, f"{type(e).__name__}: {e}")
