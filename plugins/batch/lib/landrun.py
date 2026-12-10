"""The land command's runs (BATCH_LAND=command): bin/batch-land starts the project's BATCH_LAND_CMD in the background
for a PR at its reviewed head, and reads how it is doing; the command may take longer than one call of batch-land
(a project's own merge can gate and wait on CI again), so a run outlives the call that started it.

  landrun.py state PR SHA            prints the run recorded for PR at SHA
  landrun.py start PR SHA BRANCH     starts one, unless one is recorded for PR at SHA already; prints it
  landrun.py forget PR SHA           sets a finished run's record aside, so the next start runs the command again

Each prints one JSON object: {"state": "none"|"running"|"done"|"busy", "exit": N|null, "last": "...", "log": "<path>",
"sha": "<sha>"}. busy: another head's run of the PR is still going (sha names it), and nothing was started. done: the
command finished, with exit its exit, or 255 when it died with no exit recorded; last is its output's last non-empty
line (300 characters at most). Exits 0, 1 with {"error": why} when the state folder can't be read or written or the
run can't be started, 2 on usage.

A run is `bash -c "$BATCH_LAND_CMD"` from BATCH_ROOT, in a session of its own, with no input, its output to the log,
and in its environment BATCH_LAND_PR, BATCH_LAND_SHA (the reviewed head) and BATCH_LAND_BRANCH (the PR's branch). The
command merges the PR itself, through GitHub, and never at a head the project didn't check: batch-land reads GitHub
after it to say what merged. Its state is under $BATCH_STATE/land/<PR>/: <SHA>.json, the record, and <SHA>.log; a
record set aside is <SHA>.<n>.json. A run still going is never stopped here: batch-land holds the PR (a draft, which
GitHub won't merge) instead.

Internally the detached run is `landrun.py --run RUN DIR SHA`, RUN a token in its record and its command line, so a
pid the system reused is never taken for it.
"""
import fcntl
import json
import os
import re
import secrets
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import ROOT, STATE, setting  # noqa: E402

SHA = re.compile(r"[0-9a-f]{40}")
PR = re.compile(r"[1-9][0-9]{0,9}")
BRANCH = re.compile(r"[A-Za-z0-9._/-]+")


class Failed(Exception):
    pass


def emit(obj, code=0):
    print(json.dumps(obj))
    sys.exit(code)


class Lock:
    def __init__(self, d):
        self.path = d / ".lock"

    def __enter__(self):
        try:
            self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        except OSError as e:
            raise Failed(f"can't open {self.path}: {e}") from None
        fcntl.flock(self.fd, fcntl.LOCK_EX)
        return self

    def __exit__(self, *_):
        os.close(self.fd)


def alive(rec):
    """Whether the record's run is still going: its pid answers and is that run (its token on the command line)."""
    pid = rec.get("pid")
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    try:
        out = subprocess.run(["ps", "-ww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True)
    except OSError:
        return True
    return out.returncode == 0 and str(rec.get("run", "")) in out.stdout and "<defunct>" not in out.stdout


def read(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        raise Failed(f"can't read {path}: {e}") from None


def write(path, rec):
    tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(rec))
        os.replace(tmp, path)
    except OSError as e:
        raise Failed(f"can't write {path}: {e}") from None


def last_line(log):
    try:
        lines = [x for x in log.read_text(errors="replace").splitlines() if x.strip()]
    except OSError:
        return ""
    return "".join(c for c in lines[-1] if c.isprintable())[:300] if lines else ""


def view(d, sha, rec):
    log = d / f"{sha}.log"
    if rec is None:
        return {"state": "none", "exit": None, "last": "", "log": "", "sha": sha}
    if rec.get("exit") is not None:
        return {"state": "done", "exit": rec["exit"], "last": last_line(log), "log": str(log), "sha": sha}
    if alive(rec):
        return {"state": "running", "exit": None, "last": last_line(log), "log": str(log), "sha": sha}
    return {"state": "done", "exit": 255, "last": last_line(log) or "the land command died", "log": str(log), "sha": sha}


def folder(pr):
    d = STATE / "land" / pr
    try:
        d.mkdir(parents=True, exist_ok=True, mode=0o700)
    except OSError as e:
        raise Failed(f"can't make {d}: {e}") from None
    return d


def state(pr, sha):
    d = folder(pr)
    with Lock(d):
        return view(d, sha, read(d / f"{sha}.json"))


def start(pr, sha, branch):
    cmd = setting("BATCH_LAND_CMD")
    if not cmd:
        raise Failed("BATCH_LAND_CMD is unset")
    d = folder(pr)
    with Lock(d):
        rec = read(d / f"{sha}.json")
        if rec is not None:
            return view(d, sha, rec)
        for other in d.glob("*.json"):
            s = other.name[:-5]
            if SHA.fullmatch(s) and s != sha:
                r = read(other)
                if r and r.get("exit") is None and alive(r):
                    return {"state": "busy", "exit": None, "last": last_line(d / f"{s}.log"), "log": str(d / f"{s}.log"), "sha": s}
        run = secrets.token_hex(8)
        log = d / f"{sha}.log"
        env = dict(os.environ, BATCH_LAND_PR=pr, BATCH_LAND_SHA=sha, BATCH_LAND_BRANCH=branch)
        try:
            with open(log, "wb") as f:
                child = subprocess.Popen([sys.executable, "-I", str(Path(__file__).resolve()), "--run", run, str(d), sha],
                                         cwd=str(ROOT), stdin=subprocess.DEVNULL, stdout=f, stderr=subprocess.STDOUT,
                                         env=env, start_new_session=True)
        except OSError as e:
            raise Failed(f"can't start the land command: {e}") from None
        rec = {"run": run, "pid": child.pid, "pr": int(pr), "sha": sha, "branch": branch, "started": time.time(), "exit": None}
        write(d / f"{sha}.json", rec)
        return view(d, sha, rec)


def forget(pr, sha):
    d = folder(pr)
    with Lock(d):
        p = d / f"{sha}.json"
        rec = read(p)
        if rec is None:
            return view(d, sha, None)
        if rec.get("exit") is None and alive(rec):
            return view(d, sha, rec)
        n = 1
        while (d / f"{sha}.{n}.json").exists():
            n += 1
        try:
            os.replace(p, d / f"{sha}.{n}.json")
            if (d / f"{sha}.log").exists():
                os.replace(d / f"{sha}.log", d / f"{sha}.{n}.log")
        except OSError as e:
            raise Failed(f"can't set {p} aside: {e}") from None
        return view(d, sha, None)


def runner(run, d, sha):
    """The detached run: the command, then its exit into the record, under the lock."""
    d = Path(d)
    rc = subprocess.run(["bash", "-c", setting("BATCH_LAND_CMD")], stdin=subprocess.DEVNULL).returncode
    rc = rc if rc >= 0 else 128 - rc
    with Lock(d):
        p = d / f"{sha}.json"
        rec = read(p) or {}
        if rec.get("run") == run:
            rec.update(exit=rc, finished=time.time())
            write(p, rec)


def main(argv):
    if len(argv) == 4 and argv[0] == "--run":
        runner(*argv[1:])
        return
    usage = "usage: landrun.py state|forget PR SHA | start PR SHA BRANCH"
    if not argv or argv[0] not in ("state", "start", "forget") or len(argv) != (4 if argv[0] == "start" else 3) \
            or not PR.fullmatch(argv[1]) or not SHA.fullmatch(argv[2]) or (argv[0] == "start" and not BRANCH.fullmatch(argv[3])):
        sys.stderr.write(usage + "\n")
        sys.exit(2)
    try:
        if argv[0] == "state":
            emit(state(argv[1], argv[2]))
        elif argv[0] == "start":
            emit(start(argv[1], argv[2], argv[3]))
        else:
            emit(forget(argv[1], argv[2]))
    except Failed as e:
        emit({"error": str(e)}, 1)


if __name__ == "__main__":
    main(sys.argv[1:])
