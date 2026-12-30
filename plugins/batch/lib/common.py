"""The batch settings for Python, read as lib/common.sh reads them: the project's .claude/batch.env (BATCH_SETTINGS
names another). One rule: a setting is the environment variable of its name when set and non-empty, else the file's
first line for it when non-empty, else its default. The one exception: BATCH_OTLP_URL set and empty in the environment
turns telemetry off.

  sys.path.insert(0, <the plugin's lib/>)
  from common import ROOT, STATE, GH, LIB, BIN, setting, issues_logged, SKIP_KINDS, skip_label, payload, BadSum, SUM_EXIT,
                     gate_problems, panel_address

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
from typing import NamedTuple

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


def batch_authors(read):
    """Who speaks for the batch on GitHub: the repository's owner; and the batch App's bot when one is set up, else the
    login batch-gh runs as (on an organization's repository the owner is the organization, which posts nothing).
    read(path) is gh api's JSON for path; a login that can't be read is left out."""
    who = {read("repos/{owner}/{repo}")["owner"]["login"]}
    bot = app_bot()
    if bot:
        return who | {bot}
    try:
        me = read("user").get("login")
    except Exception:  # noqa: BLE001 - an unread login only narrows who counts
        me = None
    return who | ({me} if isinstance(me, str) and me else set())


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


# The panel's second address, for the owner's other devices through Tailscale Serve (batch-panel): BATCH_PANEL_URL, off
# when unset. A full host name, since a browser sends that name as Host and Origin: letters, digits and hyphens, with a
# dot, and the last part no number, so neither localhost nor an IP address.
_PANEL_URL = re.compile(r"https://(?=[a-z0-9.-]{1,253}(?:[:/]|$))((?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+(?![0-9]+(?:[:/]|$))"
                        r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)(?::([0-9]{1,5}))?/?")


class PanelAddress(NamedTuple):
    origin: str  # as a browser gives it, the host lowercase and port 443 left out; "" when it is unset or can't be used
    host: str  # the origin's, with its port, as Host gives it; "" likewise
    users: frozenset  # the logins listed, apart by commas or spaces
    problems: list  # what is wrong, one string each


def panel_address():
    """BATCH_PANEL_URL and BATCH_PANEL_USERS, as a PanelAddress. Both can name private things, so a problem names the
    setting, never its value."""
    url, users = setting("BATCH_PANEL_URL"), frozenset(re.split(r"[\s,]+", setting("BATCH_PANEL_USERS"))) - {""}
    if not url:
        return PanelAddress("", "", users, [])
    m = _PANEL_URL.fullmatch(url.lower()) if url.isascii() else None
    port = int(m.group(2) or 443) if m else 0
    out = []
    if not 1 <= port <= 65535:
        out.append("BATCH_PANEL_URL isn't https://<full host name>, with :<port> unless it is 443 and nothing after it: the panel answers no second address")
    if not users:
        out.append("BATCH_PANEL_URL is set, but BATCH_PANEL_USERS names nobody: list your own Tailscale logins, the ones that may use the panel there. Until then it answers no second address")
    if out:
        return PanelAddress("", "", users, out)
    host = m.group(1) + (f":{port}" if port != 443 else "")
    return PanelAddress(f"https://{host}", host, users, [])


# The integration branch's name: BATCH_BRANCH_FORMAT, {lead} the lead issue's number and {batch} the batch id in it,
# {lead}-batch-{batch} by default (a project whose ruleset lets agents push only some names sets its own, such as
# issue-{lead}/batch-{batch}). An issue's own branch, which marks it taken, starts BATCH_ISSUE_BRANCH, {n} its number:
# {n}- by default. branch_problems() says what is wrong with either; batch-settings reports it, so a run never starts
# on one, and until then the defaults stand.
BATCH_ID = r"\d{4}-\d{2}-\d{2}-[1-9]\d*"
BRANCH_FORMAT, ISSUE_BRANCH_FORMAT = "{lead}-batch-{batch}", "{n}-"
_NAME = re.compile(r"[A-Za-z0-9._/-]*")


def _shape_problems(key, fmt, fields):
    out = []
    if any(fmt.count("{" + f + "}") != 1 for f in fields) or re.sub(r"\{(" + "|".join(fields) + r")\}", "", fmt).count("{"):
        out.append(f"{key} ({fmt}) must hold {' and '.join('{' + f + '}' for f in fields)} once each, and no other {{...}}")
    plain = re.sub(r"\{\w+\}", "1", fmt)
    if not _NAME.fullmatch(plain) or plain.startswith(("/", "-", ".")) or "//" in plain or ".." in plain:
        out.append(f"{key} ({fmt}) isn't a branch name: letters, digits, '.', '_', '-' and '/', no '..' or '//', "
                   "not starting with '/', '-' or '.'")
    return out


def branch_problems():
    """What is wrong with BATCH_BRANCH_FORMAT and BATCH_ISSUE_BRANCH, one string each; [] when they are sound."""
    fmt, issue = setting("BATCH_BRANCH_FORMAT", BRANCH_FORMAT), setting("BATCH_ISSUE_BRANCH", ISSUE_BRANCH_FORMAT)
    out = _shape_problems("BATCH_BRANCH_FORMAT", fmt, ("lead", "batch")) + _shape_problems("BATCH_ISSUE_BRANCH", issue, ("n",))
    if fmt.startswith("batch-"):
        out.append(f"BATCH_BRANCH_FORMAT ({fmt}) starts batch-, the build branches' names (batch-<id>/leaf-<n>)")
    if fmt.endswith("/") or fmt.endswith(".lock"):
        out.append(f"BATCH_BRANCH_FORMAT ({fmt}) can't end with '/' or '.lock'")
    if not issue.replace("{n}", ""):
        out.append(f"BATCH_ISSUE_BRANCH ({issue}) needs more than {{n}}: a branch named only by a number would mark it")
    return out


def _formats():
    if branch_problems():
        return BRANCH_FORMAT, ISSUE_BRANCH_FORMAT
    return setting("BATCH_BRANCH_FORMAT", BRANCH_FORMAT), setting("BATCH_ISSUE_BRANCH", ISSUE_BRANCH_FORMAT)


def _pattern(fmt, groups):
    out = ""
    for part in re.split(r"(\{\w+\})", fmt):
        out += groups[part[1:-1]] if part.startswith("{") and part.endswith("}") else re.escape(part)
    return out


_FMT, _ISSUE = _formats()
# BATCH_BRANCH matches a whole integration branch name; BATCH_BRANCH_IN finds one in a ref. Groups: lead, batch.
BATCH_BRANCH_IN = re.compile(_pattern(_FMT, {"lead": r"(?P<lead>\d+)", "batch": f"(?P<batch>{BATCH_ID})"}))
BATCH_BRANCH = re.compile("^" + BATCH_BRANCH_IN.pattern + "$")
# ISSUE_BRANCH matches the start of an issue's own branch name; group n.
ISSUE_BRANCH = re.compile(_pattern(_ISSUE, {"n": r"(?P<n>\d+)"}))


def branch_name(lead, batch):
    """The integration branch of the batch led by issue lead."""
    return _FMT.replace("{lead}", str(lead)).replace("{batch}", str(batch))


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


# The labels that keep an issue out of every round, named or not: these two, and the project's own (BATCH_SKIP_LABELS,
# comma-separated), such as one that holds work until the owner releases it. Matched as GitHub does, ignoring case.
SKIP_LABELS = ("wontfix", "batch", *(x.strip() for x in setting("BATCH_SKIP_LABELS").split(",") if x.strip()))


def skip_label(labels, more=()):
    """The first of SKIP_LABELS, then of `more`, that is among an issue's labels, or None."""
    has = {x.casefold() for x in labels}
    return next((x for x in (*SKIP_LABELS, *more) if x.casefold() in has), None)


# Why batch-scope skips an issue, as `kind` beside its `why`: kind -> final, whether the issue stays out whatever the
# owner answers or merges in this run. batch-next and batch-panel switch on kind, never on the words.
SKIP_KINDS = {
    "finished": True,          # every sub-issue is closed
    "parent": True,            # has open sub-issues
    "blocker-outside": True,   # an open blocker outside the batch, or one with an open sub-issue outside it (--ranked, --queue)
    "label": True,             # labeled wontfix, batch or one of BATCH_SKIP_LABELS, or (--ranked, --queue) needs-info or ready-for-human
    "excluded": True,          # in --exclude
    "other-milestone": True,   # --milestone: a sub-issue in another milestone, which nothing in scope waits on
    "milestone-closed": True,  # --milestone: the run's milestone isn't open any more
    "owner-skipped": True,     # skipped by the owner on the panel
    "owner-question": False,   # a question open on the panel
    "open-pr": False,          # an open PR closes it
    "branch": False,           # an issue branch of its (BATCH_ISSUE_BRANCH) is on origin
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
