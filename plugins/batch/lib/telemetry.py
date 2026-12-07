#!/usr/bin/env python3
"""The batch workflow's telemetry sender (the runbook's Telemetry section). Off unless BATCH_OTLP_URL is set. Each
record is appended to the running user's own spool, <state>/telemetry/spool.jsonl (lib/common.py's STATE), then
every unsent line is posted to the collector as OTLP logs of the `batch-telemetry` service. A post that fails leaves its
lines unsent for the next emit or `telemetry.py flush`, so an outage delays records and loses none.

Callers don't run this file: Bash sources lib/telemetry.sh for telemetry_emit, and batch-telemetry runs `flush`. `emit` and `flush` exit 0, or 3
after printing their one warning; they never fail otherwise.

- The collector: BATCH_OTLP_URL (.claude/batch.env), an OTLP/HTTP logs endpoint. Unset or empty, emit does nothing.
- The labels (the OTLP resource): service.name, project (BATCH_PROJECT), kind, source, host, user. Every record also
  carries `project` as an attribute, which the board filters on. All else are record attributes (Loki structured
  metadata).
- Sent is a byte offset into the spool (spool.sent): posts go in order. Appends hold spool.lock and sends hold
  send.lock, so concurrent emits by one user neither lose nor repeat a line. Sent lines older than PRUNE_DAYS are
  dropped on a send; past SPOOL_MAX_BYTES the oldest go, sent or not.
- After a failed post the next BACKOFF_S of emits only spool; a flush always tries.
- BATCH_TELEMETRY_NOW (epoch seconds) sets the clock, for tests only.
"""


import fcntl
import json
import os
import pwd
import re
import socket
import subprocess
import sys
import time
from pathlib import Path
import urllib.error
import urllib.request
from datetime import datetime, timezone

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import PROJECT, STATE, setting  # noqa: E402

SERVICE = "batch-telemetry"
LABELS = ("project", "kind", "source", "host", "user")
PRUNE_DAYS = 30
BACKOFF_S = 60
POST_TIMEOUT_S = 3
LOCK_WAIT_S = 10
SPOOL_MAX_BYTES = 32 * 1024 * 1024
BATCH = 200


class Warned(Exception):
    """A failure the caller is told of once, on stderr."""


def now():
    t = os.environ.get("BATCH_TELEMETRY_NOW")
    return float(t) if t else time.time()


def spool_dir():
    return str(STATE / "telemetry")


def collector_url():
    if "BATCH_OTLP_URL" in os.environ:
        return os.environ["BATCH_OTLP_URL"].strip() or None
    return setting("BATCH_OTLP_URL").strip() or None


def _git(*args):
    try:
        out = subprocess.run(["git", *args], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return (out.stdout.strip() or None) if out.returncode == 0 else None


def iso(t):
    return datetime.fromtimestamp(t, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def flatten(attrs):
    """Scalars as they are, a map's values as key.sub, anything else as its JSON."""
    out = {}
    for k, v in attrs.items():
        if isinstance(v, dict):
            for s, n in v.items():
                out[f"{k}.{s}"] = n if isinstance(n, (str, int, float, bool)) else json.dumps(n)
        elif isinstance(v, (str, int, float, bool)):
            out[k] = v
        elif v is not None:
            out[k] = json.dumps(v)
    return out


def context():
    """The attributes every record carries besides its kind and source."""
    ctx: dict = {
        "project": PROJECT,
        "host": socket.gethostname().split(".")[0],
        "user": pwd.getpwuid(os.geteuid()).pw_name,
    }
    head = _git("rev-parse", "HEAD")
    if head:
        ctx["repo.head"] = head
        base = _git("merge-base", "HEAD", "origin/main")
        if base:
            ctx["repo.base"] = base
        branch = os.environ.get("GITHUB_HEAD_REF") or _git("rev-parse", "--abbrev-ref", "HEAD")
        if branch and branch != "HEAD":
            ctx["repo.branch"] = branch
            m = re.match(r"(\d+)-", branch)
            if m:
                ctx["repo.issue"] = int(m.group(1))
    for env, key in (
        ("GITHUB_RUN_ID", "github.run_id"),
        ("GITHUB_RUN_ATTEMPT", "github.run_attempt"),
        ("GITHUB_JOB", "github.job"),
    ):
        if os.environ.get(env):
            ctx[key] = os.environ[env]
    return ctx


def record(kind, attrs, ctx=None):
    """One spool line: the caller's attributes, then kind, source, the time and the context, which they can't override."""
    attrs = flatten(attrs)
    rec = {k: v for k, v in attrs.items() if k not in ("kind", "time")}
    rec["kind"] = kind
    rec["source"] = str(attrs.get("source") or "adhoc")
    rec["time"] = iso(now())
    rec.update(ctx if ctx is not None else context())
    return rec


def _value(v):
    if isinstance(v, bool):
        return {"boolValue": v}
    if isinstance(v, int):
        return {"intValue": v}
    if isinstance(v, float):
        return {"doubleValue": v}
    return {"stringValue": str(v)}


def _attrs(d):
    return [{"key": k, "value": _value(v)} for k, v in d.items()]


def otlp_body(records):
    """The records as OTLP logs, one resource per label set."""
    groups = {}
    for r in records:
        key = tuple(str(r.get(k, "")) for k in LABELS)
        groups.setdefault(key, []).append(r)
    resource_logs = []
    for key, recs in groups.items():
        resource = {"service.name": SERVICE, **dict(zip(LABELS, key))}
        logs = []
        for r in recs:
            try:
                t = datetime.fromisoformat(r["time"].replace("Z", "+00:00")).timestamp()
            except (KeyError, ValueError, AttributeError):
                t = now()
            logs.append({
                "timeUnixNano": str(int(t * 1000) * 1_000_000),
                "severityText": "INFO",
                "body": {"stringValue": json.dumps(r, sort_keys=True)},
                "attributes": _attrs({k: v for k, v in r.items() if k not in LABELS}),
            })
        resource_logs.append({
            "resource": {"attributes": _attrs(resource)},
            "scopeLogs": [{"scope": {"name": SERVICE}, "logRecords": logs}],
        })
    return {"resourceLogs": resource_logs}


def post(url, records):
    data = json.dumps(otlp_body(records)).encode()
    req = urllib.request.Request(url, data=data, method="POST", headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=POST_TIMEOUT_S) as r:
            r.read()
    except urllib.error.HTTPError as e:
        raise Warned(f"the collector answered HTTP {e.code}") from None
    except (urllib.error.URLError, OSError, ValueError) as e:
        raise Warned(f"the collector can't be reached ({getattr(e, 'reason', e)})") from None


class _Busy(Exception):
    """Another process holds the lock, which wasn't waited for."""


class _Lock:
    """An exclusive flock on a file in the spool folder, waited for up to LOCK_WAIT_S, or not at all (_Busy)."""

    def __init__(self, name, wait=True):
        self.path = os.path.join(spool_dir(), name)
        self.wait = wait

    def __enter__(self):
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        deadline = time.monotonic() + LOCK_WAIT_S
        while True:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except BlockingIOError:
                if not self.wait:
                    os.close(self.fd)
                    raise _Busy() from None
                if time.monotonic() > deadline:
                    os.close(self.fd)
                    raise Warned(f"{os.path.basename(self.path)} stayed locked") from None
                time.sleep(0.02)

    def __exit__(self, *_):
        os.close(self.fd)


def _spool():
    return os.path.join(spool_dir(), "spool.jsonl")


def _sent_path():
    return os.path.join(spool_dir(), "spool.sent")


def _read_sent():
    try:
        with open(_sent_path()) as f:
            return int(f.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def _write_sent(offset):
    tmp = _sent_path() + ".tmp"
    with open(tmp, "w") as f:
        f.write(str(offset))
    os.replace(tmp, _sent_path())


def append(lines):
    os.makedirs(spool_dir(), mode=0o700, exist_ok=True)
    with _Lock("spool.lock"):
        fd = os.open(_spool(), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        try:
            os.write(fd, "".join(json.dumps(r, sort_keys=True) + "\n" for r in lines).encode())
        finally:
            os.close(fd)


def _backoff_path():
    return os.path.join(spool_dir(), "spool.backoff")


def _backing_off():
    try:
        return now() - os.path.getmtime(_backoff_path()) < BACKOFF_S
    except OSError:
        return False


def _note_failure():
    try:
        with open(_backoff_path(), "w"):
            pass
        t = now()
        os.utime(_backoff_path(), (t, t))
    except OSError:
        pass


def send(url, force=False):
    """Posts every unsent spool line in order, then prunes; returns the count sent.

    An emit (force False) returns 0 at once while another sender holds
    send.lock: that sender rereads the spool after each pass, so it sends this
    emit's line too. A flush (force) waits for the lock."""
    if not force and _backing_off():
        return 0
    try:
        lock = _Lock("send.lock", wait=force).__enter__()
    except _Busy:
        return 0
    try:
        sent = 0
        while True:
            n = _send_pass(url)
            if n is None:
                break
            sent += n
        _prune()
        return sent
    finally:
        lock.__exit__()


def _send_pass(url):
    """Posts the unsent complete lines; returns their count, or None when there were none."""
    offset = _read_sent()
    try:
        with open(_spool(), "rb") as f:
            f.seek(offset)
            data = f.read()
    except FileNotFoundError:
        return None
    complete = data[: data.rfind(b"\n") + 1]
    if not complete:
        return None
    sent = 0
    pending = []
    pending_bytes = 0
    for raw in complete.splitlines(keepends=True):
        pending_bytes += len(raw)
        try:
            pending.append(json.loads(raw))
        except ValueError:
            pass  # A torn line is skipped, not resent forever.
        if len(pending) >= BATCH:
            offset = _post_batch(url, pending, offset, pending_bytes)
            sent += len(pending)
            pending, pending_bytes = [], 0
    if pending or pending_bytes:
        offset = _post_batch(url, pending, offset, pending_bytes)
        sent += len(pending)
    return sent


def _post_batch(url, records, offset, nbytes):
    if records:
        try:
            post(url, records)
        except Warned:
            _note_failure()
            raise
        try:
            os.remove(_backoff_path())
        except OSError:
            pass
    offset += nbytes
    _write_sent(offset)
    return offset


def _line_time(raw):
    try:
        return datetime.fromisoformat(json.loads(raw)["time"].replace("Z", "+00:00")).timestamp()
    except (ValueError, KeyError, TypeError, AttributeError):
        return 0  # An unreadable line is old enough.


def _prune():
    """Drops lines from the spool's start, send.lock held: the sent ones older
    than PRUNE_DAYS, and past SPOOL_MAX_BYTES the unsent ones too, then the
    oldest until three quarters of the cap is left."""
    cutoff = now() - PRUNE_DAYS * 86400
    sent = _read_sent()
    with _Lock("spool.lock"):
        try:
            with open(_spool(), "rb") as f:
                data = f.read()
        except FileNotFoundError:
            return
        over = len(data) > SPOOL_MAX_BYTES
        lines = data.splitlines(keepends=True)
        drop = 0
        i = 0
        for raw in lines:
            if (drop >= sent and not over) or _line_time(raw) >= cutoff:
                break
            drop += len(raw)
            i += 1
        if over:
            target = len(data) - SPOOL_MAX_BYTES * 3 // 4
            while drop < target and i < len(lines):
                drop += len(lines[i])
                i += 1
        if not drop:
            return
        tmp = _spool() + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, data[drop:])
        finally:
            os.close(fd)
        os.replace(tmp, _spool())
        _write_sent(max(0, sent - drop))


def _cap():
    """Prunes a spool past SPOOL_MAX_BYTES when no other sender is at it (that one prunes)."""
    try:
        if os.path.getsize(_spool()) <= SPOOL_MAX_BYTES:
            return
        with _Lock("send.lock", wait=False):
            _prune()
    except (_Busy, OSError):
        pass


def emit_records(records):
    """Spools the records, then sends what's unsent; raises Warned with one message for whatever failed."""
    url = collector_url()
    if not url:
        return  # Telemetry is off: no collector, so nothing is spooled either.
    try:
        append(records)
    except (OSError, Warned) as e:
        problem = f"can't write the spool ({getattr(e, 'strerror', None) or e})"
        if not url:
            raise Warned(problem) from None
        try:
            post(url, records)
        except Warned as p:
            raise Warned(f"{problem}, and {p}; the record is lost") from None
        raise Warned(f"{problem}; the record was sent") from None
    try:
        if url:
            send(url)
    finally:
        _cap()  # A failed post leaves the backlog to the cap too.


def main(argv):
    try:
        if len(argv) >= 2 and argv[0] == "emit":
            try:
                attrs = json.loads(argv[2]) if len(argv) > 2 and argv[2] else {}
            except ValueError:
                raise Warned(f"{argv[1]}'s attributes aren't JSON; nothing recorded") from None
            if not isinstance(attrs, dict):
                raise Warned(f"{argv[1]}'s attributes aren't a JSON object; nothing recorded")
            emit_records([record(argv[1], attrs)])
        elif argv[:1] == ["flush"]:
            url = collector_url()
            if not url:
                raise Warned("no collector set (BATCH_OTLP_URL); the spool is kept")
            n = send(url, force=True)
            print(f"telemetry: {n} records sent")
        else:
            print("usage: telemetry.py emit <kind> <json attrs> | flush", file=sys.stderr)
            return 2
    except Warned as e:
        print(f"telemetry: warning: {e}", file=sys.stderr)
        return 3
    except Exception as e:  # noqa: BLE001 - a sender bug must not fail its caller either
        print(f"telemetry: warning: {type(e).__name__}: {e}", file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
