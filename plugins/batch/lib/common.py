"""The batch settings for Python, read as lib/common.sh reads them: the project's .claude/batch.env (BATCH_SETTINGS
names another), each line overridden by an environment variable of the same name.

  sys.path.insert(0, <the plugin's lib/>)
  from common import ROOT, STATE, GH, LIB, BIN, setting

Exits 2, after one line on stderr, when the current folder is in no git repository or the project has no settings file.
"""
import os
import re
import subprocess
import sys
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
    for line in path.read_text().splitlines():
        m = re.fullmatch(r"([A-Z_][A-Z0-9_]*)=(.*)", line)
        if not m:
            continue
        v = m.group(2).replace("$HOME", str(Path.home()))
        out[m.group(1)] = str(Path.home()) + v[1:] if v.startswith("~") else v
    return out


ROOT = _root()
_PATH = Path(os.environ.get("BATCH_SETTINGS") or ROOT / ".claude" / "batch.env")
if not _PATH.is_file():
    _die(f"no settings file {_PATH} (the batch plugin's README, Settings)")
_FILE = _load(_PATH)


def setting(name, default=""):
    return os.environ.get(name) or _FILE.get(name) or default


PROJECT = setting("BATCH_PROJECT") or ROOT.name
STATE = Path(setting("BATCH_STATE") or Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "batch" / PROJECT)
GH = setting("BATCH_GH") or str(BIN / "batch-gh")
# As lib/common.sh sets them.
OWNER_PATHS = setting("BATCH_OWNER_PATHS") or r"^(\.claude/|\.github/|CLAUDE\.md$|AGENTS\.md$)"
LAND = setting("BATCH_LAND") or "gh"
WORKTREES = setting("BATCH_WORKTREES") or str(ROOT.parent / f"{PROJECT}-worktrees")
# The integration branch: <lead issue>-batch-<batch id>.
BATCH_BRANCH = re.compile(r"^(\d+)-batch-(\d{4}-\d{2}-\d{2}-[1-9]\d*)$")
