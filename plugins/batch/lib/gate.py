"""batch-gate --into BRANCH --at SHA [--again]: the Gate step's run of the project's gate, as a command step (the
runbook, What each command does: Gate). bin/batch-gate runs this once it has loaded the settings (lib/common.sh), so the
gate commands see the same environment as in its no-argument mode.

  batch-gate --into BRANCH --at SHA [--again]

BRANCH's worktree is the one `git worktree list --porcelain` names for it, in the repository the current folder is in.
Runs are keyed by (BRANCH, SHA); their state is under $BATCH_STATE/gate/<BRANCH, / as _>/: <SHA>.json, the record, and
<SHA>.log, the gate's output (the 5 newest pairs of a branch are kept; a running one never goes).

With no run recorded for SHA (a run another SHA superseded counts as none), or with --again (which discards SHA's
finished record first, and is refused while SHA's run is still going), it checks, else answers "refused" with why:
  no-worktree:  no worktree has BRANCH checked out
  dirty:        `git status --porcelain` in it isn't empty (ignored files are fine)
  head-moved:   its HEAD isn't SHA, or, after `git fetch origin +refs/heads/BRANCH:refs/remotes/origin/BRANCH`,
                origin/BRANCH isn't SHA
Then a run still going for another SHA of BRANCH is stopped (its process group killed, its record "superseded"), the
worktree is checked again (a killed gate can leave it changed: refused, dirty or head-moved), and a new run starts,
detached in the worktree (a session of its own, so it outlives the call): BATCH_PR_GATE first when set, then
BATCH_GATE, each through `bash -c`, logged under a "== <setting>: <command>" line, as the no-argument mode does. When
BATCH_PR_GATE fails, the run can't pass any more: BATCH_GATE isn't started, a line of the log says so and why, and only
the check of the worktree below follows.

Then it waits: it reads the record every BATCH_GATE_POLL_S (15) seconds until the run is finished or BATCH_GATE_WAIT_S
(480, at most 540) seconds have passed since it began, and prints the last state: pass, fail, or pending. A call for a
SHA whose run finished prints the recorded result at once and never runs it again. A run whose process is gone with no
result is a fail, ["the gate run died"]. A run superseded while this call waited on it is refused, why "superseded: ...".

A finished run passes when both commands exited 0 and, after them, the worktree's HEAD is still SHA and its
`git status --porcelain` empty; one that changed the worktree fails, its failed ending "the gate changed the worktree".
failed lists, in order and each once: "BATCH_PR_GATE" when that failed; the names of the log's "<check>: fail" lines
(control characters out, at most 120 characters, at most 20 names); "exit <N>" when BATCH_GATE failed and named no
check. It never pushes, commits or edits anything.

Prints, as its last line, compact JSON with its keys in this order:
  {"state":"pass|fail|pending|refused","head":"<SHA>","failed":[...],"why":"...","log":"<path>","crc":"<bytes>:<crc32>"}
head is SHA in every state (a refusal says the real HEAD or origin sha in why); why is "" unless refused; log is "" when
no run is recorded. crc is lib/common.py's payload_sum of the UTF-8 bytes of {"state","head","failed"} exactly as
printed: what JSON.stringify({state, head, failed}) gives for the parsed values.

Exits 0 with any of those; 1 with {"error": why} when git or the state folder can't be read or written (a failed
fetch included) or the run can't be started; 2 on usage: bad arguments, BRANCH not a branch name, SHA not a full sha,
BATCH_GATE unset, or BATCH_GATE_WAIT_S / BATCH_GATE_POLL_S unsound (lib/common.sh, batch_gate_problems).

Internally the detached run is `gate.py --run RUN DIR SHA WORKTREE`, RUN a token in its record and its command line, so
a pid the system reused is never taken for it.
"""
import argparse
import fcntl
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from common import GATE_POLL_S, GATE_WAIT_S, ROOT, STATE, gate_problems, payload_sum, setting  # noqa: E402

REF = re.compile(r"[\w./-]+")
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
KEEP = 5
NAMES, NAME_LEN = 20, 120
CHECK = re.compile(r"^(\S.*): fail$")
ANSI = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b[@-_]")
CTRL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
DIED, CHANGED = "the gate run died", "the gate changed the worktree"


class Failed(Exception):
    pass


def compact(obj):
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def git(*args, at, check=True):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    out = subprocess.run(["git", "-C", str(at), *args], capture_output=True, encoding="utf-8", errors="replace",
                         stdin=subprocess.DEVNULL, env=env)
    if check and out.returncode != 0:
        raise Failed(f"git {' '.join(args[:3])}: {(out.stderr.strip() or out.stdout.strip())[:300]}")
    return out


def worktree(branch):
    at = None
    for line in git("worktree", "list", "--porcelain", at=ROOT).stdout.splitlines():
        if line.startswith("worktree "):
            at = line[9:]
        elif line == f"branch refs/heads/{branch}":
            return at
    return None


def head_and_status(wt):
    """(HEAD sha, `git status --porcelain` lines) of the worktree."""
    head = git("rev-parse", "HEAD", at=wt).stdout.strip()
    status = git("status", "--porcelain", at=wt).stdout.splitlines()
    return head, status


def tree_problem(wt, sha):
    """Why the worktree isn't clean at sha, as a refusal's why, or None."""
    head, status = head_and_status(wt)
    if status:
        more = f" and {len(status) - 3} more" if len(status) > 3 else ""
        return f"dirty: the worktree has changes: {'; '.join(s.strip() for s in status[:3])}{more}"
    if head != sha:
        return f"head-moved: the worktree's HEAD is {head}, not {sha}"
    return None


# The record of each run: <sha>.json, written whole (a temporary file renamed), only under the branch's lock.
def path_of(d, sha, ext):
    return d / f"{sha}.{ext}"


def read(d, sha):
    p = path_of(d, sha, "json")
    try:
        return json.loads(p.read_text())
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        raise Failed(f"can't read {p}: {e}") from None


def write(d, sha, rec):
    p = path_of(d, sha, "json")
    t = d / f".{sha}.{os.getpid()}.tmp"
    try:
        t.write_text(json.dumps(rec) + "\n")
        os.replace(t, p)
    except OSError as e:
        raise Failed(f"can't write {p}: {e}") from None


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
    """Whether the record's run is still going: its pid answers and is that run (its token is on the command line), not
    a zombie or a pid the system reused."""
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


def stop(rec):
    """Kills a run's process group: TERM, then KILL when it is still there after 5 s."""
    pid = rec["pid"]
    for sig, grace in ((signal.SIGTERM, 5.0), (signal.SIGKILL, 2.0)):
        try:
            os.killpg(pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        end = time.monotonic() + grace
        while time.monotonic() < end:
            try:
                os.killpg(pid, 0)
            except (ProcessLookupError, PermissionError):
                return
            time.sleep(0.1)


def rotate(d, keep):
    """Keeps the newest KEEP runs of the branch (by start), a record and its log each; never one still running."""
    stems = {p.name.split(".")[0] for p in d.iterdir() if SHA.fullmatch(p.name.split(".")[0]) and p.suffix in (".json", ".log")}
    runs = []
    for s in stems:
        try:
            rec = json.loads(path_of(d, s, "json").read_text())
        except (OSError, ValueError):
            rec = {}
        if rec.get("state") == "running" and s not in keep:
            keep = keep | {s}
        try:
            when = float(rec.get("started") or max(p.stat().st_mtime for p in (path_of(d, s, "json"), path_of(d, s, "log")) if p.exists()))
        except (ValueError, TypeError, OSError):
            when = 0.0
        runs.append((when, s))
    runs.sort(reverse=True)
    kept = set(keep)
    for _, s in runs:
        if len(kept) < KEEP:
            kept.add(s)
    for _, s in runs:
        if s not in kept:
            for ext in ("json", "log"):
                try:
                    path_of(d, s, ext).unlink()
                except FileNotFoundError:
                    pass


def answer(state, sha, failed=(), why="", log=""):
    failed = list(failed)
    crc = payload_sum(compact({"state": state, "head": sha, "failed": failed}).encode("utf-8"))
    if why:
        sys.stderr.write(f"gate: {why}\n")
    sys.stdout.flush()
    line = compact({"state": state, "head": sha, "failed": failed, "why": why, "log": log, "crc": crc})
    sys.stdout.buffer.write(line.encode("utf-8") + b"\n")
    sys.stdout.flush()
    sys.exit(0)


def error(why):
    sys.stderr.write(f"gate: {why}\n")
    sys.stdout.flush()
    sys.stdout.buffer.write(compact({"error": why}).encode("utf-8") + b"\n")
    sys.exit(1)


def finished(rec):
    return rec is not None and rec.get("state") in ("pass", "fail")


def result(rec, sha):
    answer(rec["state"], sha, rec.get("failed") or [], "", rec.get("log", ""))


def start(d, branch, sha, again):
    """Under the branch's lock: the recorded run for sha, or a new one started; returns (record, Popen or None). Answers
    at once for a finished run or a refusal."""
    with Lock(d):
        rec = read(d, sha)
        if rec and rec.get("state") == "running" and not alive(rec):
            rec = dict(rec, state="fail", failed=[DIED], finished=time.time())
            write(d, sha, rec)
        if again and rec:
            if rec.get("state") == "running":
                answer("refused", sha, why=f"running: the gate run for {sha} is still going: ask without --again to wait for it", log=rec.get("log", ""))
            for ext in ("json", "log"):
                try:
                    path_of(d, sha, ext).unlink()
                except FileNotFoundError:
                    pass
            rec = None
        if finished(rec):
            result(rec, sha)
        if rec and rec.get("state") == "running":
            return rec, None
        # No run for sha (or one superseded): the preconditions, then a new run.
        wt = worktree(branch)
        if not wt or not Path(wt).is_dir():
            answer("refused", sha, why=f"no-worktree: no worktree has {branch} checked out")
        why = tree_problem(wt, sha)
        if why:
            answer("refused", sha, why=why)
        git("fetch", "-q", "--no-tags", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}", at=wt)
        origin = git("rev-parse", "-q", "--verify", f"refs/remotes/origin/{branch}^{{commit}}", at=wt, check=False).stdout.strip()
        if origin != sha:
            answer("refused", sha, why=f"head-moved: origin/{branch} is {origin or 'missing'}, not {sha}")
        for p in sorted(d.glob("*.json")):
            other = p.name[:-5]
            if other == sha or not SHA.fullmatch(other):
                continue
            o = read(d, other)
            if o and o.get("state") == "running":
                if alive(o):
                    stop(o)
                write(d, other, dict(o, state="superseded", superseded_by=sha, finished=time.time()))
        why = tree_problem(wt, sha)
        if why:
            answer("refused", sha, why=why)
        run = secrets.token_hex(8)
        log = path_of(d, sha, "log")
        try:
            child = subprocess.Popen([sys.executable, "-I", str(Path(__file__).resolve()), "--run", run, str(d), sha, wt], cwd=wt,
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                     start_new_session=True, close_fds=True)
        except OSError as e:
            raise Failed(f"can't start the gate run: {e}") from None
        rec = {"state": "running", "head": sha, "failed": [], "log": str(log), "run": run, "pid": child.pid,
               "started": time.time()}
        write(d, sha, rec)
        rotate(d, {sha})
        return rec, child


def wait(d, sha, rec, child, deadline, poll):
    while True:
        if child is not None:
            child.poll()
        if rec is None:
            raise Failed(f"the record of the gate run for {sha} is gone")
        state = rec.get("state")
        if state in ("pass", "fail"):
            result(rec, sha)
        if state == "superseded":
            answer("refused", sha, why=f"superseded: a gate run for {rec.get('superseded_by', 'another sha')} replaced it", log=rec.get("log", ""))
        if state == "running" and not alive(rec):
            with Lock(d):
                now = read(d, sha)
                if now and now.get("state") == "running" and now.get("run") == rec.get("run") and not alive(now):
                    now = dict(now, state="fail", failed=[DIED], finished=time.time())
                    write(d, sha, now)
            rec = now
            continue
        left = deadline - time.monotonic()
        if left <= 0:
            answer("pending", sha, log=rec.get("log", ""))
        time.sleep(min(poll, left))
        rec = read(d, sha)


def names(lines):
    out = []
    for line in lines:
        m = CHECK.match(ANSI.sub("", line).rstrip("\r"))
        if m:
            n = CTRL.sub("", m.group(1)).strip()[:NAME_LEN]
            if n:
                out.append(n)
    return out


def runner(run, d, sha, wt):
    """The detached run: the commands, the worktree's check after them, and the record, if it is still this run's."""
    d = Path(d)
    log = path_of(d, sha, "log")
    failed, ok = [], True
    # Appending, so each command's output lands after its "==" line, and where it starts is the file's size.
    fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_APPEND, 0o600)

    def one(name):
        cmd = setting(name)
        os.write(fd, f"== {name}: {cmd}\n".encode("utf-8"))
        start = os.fstat(fd).st_size
        code = subprocess.run(["bash", "-c", cmd], stdin=subprocess.DEVNULL, stdout=fd, stderr=subprocess.STDOUT).returncode
        code = code if code >= 0 else 128 - code
        with open(log, "rb") as r:
            r.seek(start)
            lines = r.read().decode("utf-8", "replace").split("\n")
        return code, names(lines)

    try:
        if setting("BATCH_PR_GATE"):
            code, found = one("BATCH_PR_GATE")
            if code:
                ok = False
                failed += ["BATCH_PR_GATE"] + found
                os.write(fd, f"== BATCH_GATE not run: BATCH_PR_GATE failed (exit {code})\n".encode("utf-8"))
        if ok:
            code, found = one("BATCH_GATE")
            if code:
                ok = False
                failed += found or [f"exit {code}"]
        try:
            head, status = head_and_status(wt)
            changed = head != sha or bool(status)
            seen = [f"HEAD {head}"] + status
        except Failed as e:
            changed, seen = True, [str(e)]
        if changed:
            ok = False
            failed.append(CHANGED)
            os.write(fd, f"== {CHANGED}:\n".encode("utf-8") + "\n".join(seen[:40]).encode("utf-8", "replace") + b"\n")
    finally:
        os.close(fd)
    failed = list(dict.fromkeys(failed))
    failed = failed[:NAMES] + ([CHANGED] if CHANGED in failed[NAMES:] else [])
    with Lock(d):
        rec = read(d, sha)
        if not rec or rec.get("run") != run or rec.get("state") != "running":
            return
        write(d, sha, dict(rec, state="pass" if ok else "fail", failed=[] if ok else failed, finished=time.time()))


def seconds(name, default):
    return int(setting(name, default))


def main():
    if len(sys.argv) == 6 and sys.argv[1] == "--run":
        try:
            runner(*sys.argv[2:])
        except Failed:
            pass  # the record stays running, and its dead pid makes it a fail
        return
    ap = argparse.ArgumentParser(prog="batch-gate", usage="batch-gate [--into BRANCH --at SHA [--again]]")
    ap.add_argument("--into", required=True)
    ap.add_argument("--at", required=True)
    ap.add_argument("--again", action="store_true")
    a = ap.parse_args()
    parts = a.into.split("/")
    if not REF.fullmatch(a.into) or a.into.startswith("-") or any(p in ("", ".", "..") for p in parts) or a.into.endswith(".lock"):
        ap.error(f"{a.into} isn't a branch name")
    if not SHA.fullmatch(a.at):
        ap.error(f"--at {a.at} isn't a full sha")
    if not setting("BATCH_GATE"):
        ap.error("BATCH_GATE is unset in .claude/batch.env: set it to the command the project's CI runs")
    problems = gate_problems()
    if problems:
        ap.error("; ".join(problems))
    deadline = time.monotonic() + seconds("BATCH_GATE_WAIT_S", GATE_WAIT_S)
    d = STATE / "gate" / a.into.replace("/", "_")
    try:
        d.mkdir(parents=True, exist_ok=True)
        rec, child = start(d, a.into, a.at, a.again)
        wait(d, a.at, rec, child, deadline, seconds("BATCH_GATE_POLL_S", GATE_POLL_S))
    except (Failed, OSError) as e:  # OSError: the state folder, or git or python3 not to be run
        error(str(e))


if __name__ == "__main__":
    main()
