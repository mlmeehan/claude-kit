"""The batch settings for Python, read as lib/common.sh reads them: the project's .claude/batch.env (BATCH_SETTINGS
names another). One rule: a setting is the environment variable of its name when set and non-empty, else the file's
first line for it when non-empty, else its default. The one exception: BATCH_OTLP_URL set and empty in the environment
turns telemetry off.

  sys.path.insert(0, <the plugin's lib/>)
  from common import ROOT, STATE, GH, LIB, BIN, setting, issues_logged, SKIP_KINDS, payload, BadSum, SUM_EXIT,
                     gate_problems

Exits 2, after one line on stderr, when the current folder is in no git repository or the project has no settings file.

Run as a script, it checks one payload for a shell script (lib/common.sh, batch_payload):
  python3 common.py payload B64 SUM    prints the text; exits 65 (SUM_EXIT) when it doesn't match SUM, 2 when B64
                                       isn't base64 or UTF-8
"""
import base64
import binascii
import os
import re
import subprocess
import sys
import zlib
from pathlib import Path

LIB = Path(__file__).resolve().parent
BIN = LIB.parent / "bin"


def _die(why):
    sys.stderr.write(f"batch: {why}\n")
    sys.exit(2)


def _root():
    if os.environ.get("BATCH_ROOT"):
        return Path(os.environ["BATCH_ROOT"])
    out = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], capture_output=True, text=True)
    if out.returncode != 0:
        _die(f"{os.getcwd()} is in no git repository")
    return Path(out.stdout.strip()).parent


def _load(path):
    out = {}
    for line in path.read_text().split("\n"):
        m = re.fullmatch(r"([A-Z_][A-Z0-9_]*)=(.*)", line.removesuffix("\r"))
        if not m:
            continue
        v = m.group(2).replace("$HOME", str(Path.home()))
        # The first line for a key counts, as in the shell.
        out.setdefault(m.group(1), str(Path.home()) + v[1:] if v.startswith("~") else v)
    return out


ROOT = _root()
_PATH = Path(os.environ.get("BATCH_SETTINGS") or ROOT / ".claude" / "batch.env")
if not _PATH.is_file():
    _die(f"no settings file {_PATH} (the batch plugin's README, Settings)")
_FILE = _load(_PATH)


def setting(name, default=""):
    env = os.environ.get(name)
    if env or (name == "BATCH_OTLP_URL" and env is not None):
        return env
    return _FILE.get(name) or default


PROJECT = setting("BATCH_PROJECT") or ROOT.name
STATE = Path(setting("BATCH_STATE") or Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "batch" / PROJECT)
GH = setting("BATCH_GH") or str(BIN / "batch-gh")
# The gate's waits (batch-gate --into), lib/common.sh's defaults and its batch_gate_problems rule: whole seconds above
# 0, the wait at most 540, so a call ends inside the workflow's 600 s Bash call.
GATE_WAIT_S, GATE_POLL_S = "480", "15"
_SECONDS = re.compile(r"[1-9][0-9]{0,4}")


def app_bot():
    """The batch App's bot login, <BATCH_APP_SLUG>[bot], when the file BATCH_APP_ENV names sets a slug; else ""."""
    env = setting("BATCH_APP_ENV")
    if env and Path(env).is_file():
        for line in Path(env).read_text().splitlines():
            k, _, v = line.partition("=")
            if k.strip() == "BATCH_APP_SLUG" and v.strip().strip('"'):
                return v.strip().strip('"') + "[bot]"
    return ""


def gate_problems():
    """The gate's wait settings' problems, one string each; [] when they are sound."""
    out = []
    wait = setting("BATCH_GATE_WAIT_S", GATE_WAIT_S)
    for k, v in (("BATCH_GATE_WAIT_S", wait), ("BATCH_GATE_POLL_S", setting("BATCH_GATE_POLL_S", GATE_POLL_S))):
        if not _SECONDS.fullmatch(v):
            out.append(f"{k} ({v}) isn't a whole number of seconds above 0")
    if _SECONDS.fullmatch(wait) and int(wait) > 540:
        out.append(f"BATCH_GATE_WAIT_S ({wait}) is over 540: one batch-gate call has to end inside the workflow's 600 s Bash call")
    return out


# The integration branch: <lead issue>-batch-<batch id>.
BATCH_BRANCH = re.compile(r"^(\d+)-batch-(\d{4}-\d{2}-\d{2}-[1-9]\d*)$")


# A payload: issue text the workflow passes as one base64 argument (--b64, --state-b64), with --sum <bytes>:<crc32>,
# the UTF-8 length and CRC-32 (8 lowercase hex digits, zlib's) of the decoded bytes, which workflows/batch.js computes.
# A command agent retypes the argument, and a character it gets wrong can still decode to JSON that parses: the sum
# catches it before the script acts. A missing or malformed sum is refused alike: an agent dropped the argument.
SUM_EXIT = 65
_SUM = re.compile(r"(\d+):([0-9a-f]{8})")


class BadSum(Exception):
    """The payload doesn't match its sum, or has none: exit SUM_EXIT."""


def payload_sum(raw):
    """The --sum of these bytes: "<length>:<crc32>"."""
    return f"{len(raw)}:{zlib.crc32(raw) & 0xFFFFFFFF:08x}"


def payload(b64, total):
    """The UTF-8 text a base64 argument carries, once its bytes match total (--sum). Raises BadSum on a sum that is
    missing, malformed or different, ValueError when b64 isn't base64 or the bytes aren't UTF-8."""
    if not total:
        raise BadSum("the base64 argument came without its --sum: run the command exactly as given")
    if not _SUM.fullmatch(total):
        raise BadSum(f"--sum {total!r} isn't <bytes>:<crc32>: run the command exactly as given")
    try:
        raw = base64.b64decode(b64, validate=True)
    except binascii.Error:
        raise ValueError("the base64 argument isn't standard base64") from None
    got = payload_sum(raw)
    if got != total:
        raise BadSum(f"the base64 argument doesn't match its --sum ({got}, not {total}): a character was retyped wrong; nothing was done")
    return raw.decode("utf-8")


# The issues a batch's commits name: each "GH #<n>:" subject (the runbook, Build and Merge to integration).
SUBJECT = re.compile(r"^GH #(\d+):", re.M)


def issues_logged(*log_args, at=None):
    """The issues "GH #<n>:" subjects name in `git log --format=%s <log_args>`, in log order, each once; None when git
    fails. batch-scope (--on) and batch-ledger read what merged with it."""
    out = subprocess.run(["git", *(["-C", str(at)] if at else []), "log", "--format=%s", *log_args], capture_output=True, text=True)
    if out.returncode != 0:
        return None
    return list(dict.fromkeys(int(n) for n in SUBJECT.findall(out.stdout)))


# Why batch-scope skips an issue, as `kind` beside its `why`: kind -> final, whether the issue stays out whatever the
# owner answers or merges in this run. batch-next and batch-panel switch on kind, never on the words.
SKIP_KINDS = {
    "finished": True,          # every sub-issue is closed
    "parent": True,            # has open sub-issues
    "blocker-outside": True,   # an open blocker outside the batch (--ranked, --queue)
    "label": True,             # labeled wontfix or batch, or (--ranked, --queue) needs-info or ready-for-human
    "excluded": True,          # in --exclude
    "owner-skipped": True,     # skipped by the owner on the panel
    "owner-question": False,   # a question open on the panel
    "open-pr": False,          # an open PR closes it
    "branch": False,           # a <n>- branch is on origin
    "cycle": True,             # in a dependency cycle
    "waits-skipped": True,     # waits on a skipped issue
    "builds-from-main": False,  # --on: needs nothing on the branch
    "waits-from-main": False,   # --on: waits on an issue that builds from main
}


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] != "payload":
        _die("usage: common.py payload B64 SUM")
    try:
        sys.stdout.write(payload(sys.argv[2], sys.argv[3]))
    except BadSum as e:
        sys.stderr.write(f"batch: {e}\n")
        sys.exit(SUM_EXIT)
    except ValueError as e:
        _die(str(e))
