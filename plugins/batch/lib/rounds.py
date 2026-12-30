"""A round's record, worked out from the files Claude Code keeps of its workflow runs (the runbook, Round records).
bin/batch-tally is its command.

  runs(batch=None)        {batch id: [Run]}: this project's workflow runs, oldest first
  build(batch, runs, rnd) the record: rnd is the panel's round record, or None
  keep(record, runs)      writes <state>/history/<batch>.json, and the files it came from as raw/<batch>.tar.gz
  kept(batch)             the record kept for a batch, or None

A run leaves a journal and one transcript an agent under <session>/subagents/workflows/<run>/, and, once it ended, a run
file, <session>/workflows/<run>.json: each agent's start and duration, the run's log, arguments and result. That file is
Claude Code's own and undocumented, so nothing here depends on it: with none, or one of another shape, the times come
from the transcripts, and what only the script's result says is left out. Anything unreadable is left out likewise. A run
stopped and resumed has the run file of its last leg alone, which gives every step it replayed the time of the resume:
those steps' times come from their transcripts, and the time between the legs isn't the round's.

Earlier versions of the workflow named steps otherwise (a lens or a refuter for each slice or finding, a fixer for each
issue) and answered in other shapes. Both are read here, so past rounds can be imported.
"""
import gzip
import hashlib
import io
import json
import os
import re
import subprocess
import tarfile
import time
from datetime import datetime
from pathlib import Path

from common import BATCH_ID, LIB, PROJECT, ROOT, STATE, setting

SCHEMA = 1
HISTORY = STATE / "history"
KINDS = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
ISSUE = re.compile(r"#(\d+)\b")
PASS = re.compile(r"^(?P<role>\S+)(?: (?P<group>.+?))? r(?P<n>\d+)$")
SLACK = 1.0  # seconds: a step starts this soon after the one it waited on
MAX_FINDINGS = 20  # per lens and pass, workflows/batch.js's MAX_FINDINGS
# The settings that change how a round goes, so two rounds are compared only when these are alike. Never a key, a
# command that prints one, or an address.
SHAPING = ("BATCH_JEV", "BATCH_JEV_MODEL", "BATCH_SETTLE_TOPICS", "BATCH_LAND", "BATCH_GATE", "BATCH_PR_GATE", "BATCH_GENERATED", "BATCH_SHARED_OK", "BATCH_MIGRATIONS", "BATCH_OWNER_PATHS",
           "BATCH_WORKTREE_GB", "BATCH_MIN_FREE_GB", "BATCH_MIN_MEM_GB", "BATCH_MAX_LOAD")
# The kinds of reason an issue is left out for, in the words of versions of the workflow that gave no kind.
LEFT_WORDS = (("waits on the owner", "owner-answer"), ("triage died", "triage-died"), ("too large", "split"), ("round full", "full"),
              ("second migration", "migration"), ("more migrations than", "migration"), ("overlaps ", "overlap"), ("open PR", "open-pr"), ("every sub-issue", "finished"),
              ("waits on skipped", "waits-skipped"))


def plugin_commit():
    """The commit of the plugin running now: the folder it is installed in is named by it, and a checkout knows its own."""
    if re.fullmatch(r"[0-9a-f]{12,40}", LIB.parent.name):
        return LIB.parent.name[:12]
    try:
        out = subprocess.run(["git", "-C", str(LIB), "rev-parse", "--short=12", "HEAD"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    return out.stdout.strip()[:12] or None if out.returncode == 0 else None


# What ships with the plugin but shapes no round: what measures one afterwards, what only shows it, and the runbook's
# sections no agent reads that only describe what is elsewhere (Command is the owner's copy of an agent's definition,
# Report is batch-panel's). A change to these
# alone leaves the workflow's version as it was. README.md, skills/ and the manifest are outside PARTS already.
PARTS = ("workflows", "agents", "hooks", "bin", "lib", "reference")
MEASURING = {"batch-tally", "batch-telemetry", "batch-record", "batch-bucket", "batch-retro", "rounds.py", "escalations.py", "defects.py", "retro.py",
             "s3.py", "telemetry.py", "telemetry.sh", "dashboard.json", "dashboard-trends.json", "panel.html"}
MEASURING_SECTIONS = ("Contents", "Command", "Report", "Round records", "Retro", "Telemetry", "Board")


def workflow_version():
    """A digest of the files that shape a round: two plugin commits with the same one ran the same workflow."""
    h = hashlib.sha256()
    for p in sorted(x for part in PARTS for x in (LIB.parent / part).rglob("*")):
        if not p.is_file() or p.name in MEASURING or p.suffix == ".pyc":
            continue
        data = p.read_bytes()
        if p.name == "batch-workflow.md":
            parts = re.split(r"^(?=## )", data.decode("utf-8"), flags=re.M)
            data = "".join(x for x in parts if x.split("\n", 1)[0][3:].strip() not in MEASURING_SECTIONS).encode()
        h.update(f"{p.relative_to(LIB.parent).as_posix()}\0{hashlib.sha256(data).hexdigest()}\n".encode())
    return h.hexdigest()[:12]


def shaping():
    return {k: setting(k) for k in SHAPING if setting(k)}


def left_kind(why):
    if re.match(r"waits on #", why):
        return "waits-skipped" if why.endswith("(skipped)") else "blocker"
    return next((kind for words, kind in LEFT_WORDS if why.startswith(words)), None)


def read_jsonl(path):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    v = json.loads(line)
                except ValueError:
                    continue
                if isinstance(v, dict):
                    out.append(v)
    except OSError:
        pass
    return out


def read_json(path):
    try:
        v = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return v if isinstance(v, dict) else {}


def ts(s):
    try:
        return datetime.fromisoformat(str(s).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def number(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def dicts(v):
    return [x for x in v if isinstance(x, dict)] if isinstance(v, list) else []


def ints(v):
    return [x for x in v if isinstance(x, int) and not isinstance(x, bool)] if isinstance(v, list) else []


def said(result):
    """What a step answered, as an object: its own answer, or the JSON a command step's last line holds."""
    if not isinstance(result, dict):
        return {}
    line = result.get("out") if "exit" in result else result.get("line") if set(result) <= {"ok", "line"} else None
    if not isinstance(line, str):
        return result
    last = (line.strip().splitlines() or [""])[-1].strip()
    try:
        v, _ = json.JSONDecoder().raw_decode(last)
    except ValueError:
        return {}
    return v if isinstance(v, dict) else {}


# --- the files -----------------------------------------------------------------

def projects_root():
    if os.environ.get("BATCH_JOURNALS_DIR"):
        return Path(os.environ["BATCH_JOURNALS_DIR"])
    return Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude") / "projects"


_mine = {}


def in_project(cwd):
    """Whether a session that worked in cwd was this project's: in its checkout, its worktrees folder, or another
    worktree of its repository."""
    if cwd not in _mine:
        p, root = Path(os.path.realpath(cwd)), Path(os.path.realpath(ROOT))
        trees = Path(os.path.realpath(setting("BATCH_WORKTREES") or f"{root.parent}/{ROOT.name}-worktrees"))
        ok = any(d == p or d in p.parents for d in (root, trees))
        if not ok and p.is_dir():
            try:
                out = subprocess.run(["git", "-C", str(p), "rev-parse", "--path-format=absolute", "--git-common-dir"],
                                     capture_output=True, text=True, timeout=10)
                ok = out.returncode == 0 and Path(os.path.realpath(out.stdout.strip())).parent == root
            except (OSError, subprocess.SubprocessError):
                ok = False
        _mine[cwd] = ok
    return _mine[cwd]


class Run:
    """One workflow run: its folder (journal and transcripts), and its run file when it has one."""

    def __init__(self, journal):
        self.dir = Path(journal).parent
        self.id = self.dir.name
        self.session = self.dir.parents[2]
        self.journal = Path(journal)
        self.file = self.session / "workflows" / f"{self.id}.json"
        self.entries = read_jsonl(journal)
        self._meta = None

    @property
    def meta(self):
        if self._meta is None:
            self._meta = read_json(self.file)
        return self._meta

    @property
    def result(self):
        r = self.meta.get("result")
        return r if isinstance(r, dict) else {}

    def batch(self):
        """The id its `batch id` step answered, or None: not a batch run, or one that died before it."""
        keys = {e.get("key") for e in self.entries if e.get("type") == "started" and e.get("label") == "batch id"}
        for e in self.entries:
            if e.get("type") == "result" and e.get("key") in keys:
                r = e.get("result")
                out = (r.get("out") or r.get("line") or "") if isinstance(r, dict) else r
                word = (str(out or "").split() or [""])[0]
                if re.fullmatch(BATCH_ID, word):
                    return word
        return None

    def cwd(self):
        """The folder its agents worked in, or None when no transcript says."""
        for e in self.entries:
            if e.get("type") != "started" or not e.get("agentId"):
                continue
            for x in read_jsonl(self.dir / f"agent-{e['agentId']}.jsonl"):
                if isinstance(x.get("cwd"), str) and x["cwd"]:
                    return x["cwd"]
        return None

    def started(self):
        t = number(self.meta.get("startTime"))
        if t is not None:
            return t / 1000
        try:
            return self.journal.stat().st_mtime
        except OSError:
            return 0

    def agents(self):
        """The agent id of every step it started."""
        return {e["agentId"] for e in self.entries if e.get("type") == "started" and e.get("agentId")}

    def live(self):
        """Whether it may still be running: its journal written in the last hour, and no run file since. A resumed run has
        the one from before until it ends."""
        try:
            wrote = self.journal.stat().st_mtime
            return time.time() - wrote < 3600 and not (self.file.exists() and self.file.stat().st_mtime > wrote - SLACK)
        except OSError:
            return False


def runs(batch=None):
    """{batch id: [Run]} for this project's workflow runs under the projects folder, each list oldest first. Two
    projects on one computer can hold the same id, so a run counts only when it worked in this project; one whose
    transcripts don't say where it worked counts."""
    found = {}
    for p in sorted(projects_root().glob("*/*/subagents/workflows/*/journal.jsonl")):
        r = Run(p)
        b = r.batch()
        if not b or (batch and b != batch):
            continue
        cwd = r.cwd()
        if cwd is None or in_project(cwd):
            found.setdefault(b, []).append(r)
    for xs in found.values():
        xs.sort(key=lambda r: (r.started(), r.id))
    return found


# --- steps ---------------------------------------------------------------------

def usage(path):
    """A transcript's tokens by model (each API message once), its first and last times, and its [batch-step] tag."""
    seen, by_model, times, tag = set(), {}, [], {}
    for e in read_jsonl(path):
        t = ts(e["timestamp"]) if e.get("timestamp") else None
        if t is not None:
            times.append(t)
        m = e.get("message") if isinstance(e.get("message"), dict) else None
        if not m:
            continue
        if e.get("type") == "user" and not tag:
            c = m.get("content")
            tag = step_tag(c if isinstance(c, str) else " ".join(str(x.get("text") or "") for x in dicts(c)))
        if e.get("type") != "assistant" or not isinstance(m.get("usage"), dict):
            continue
        mid = m.get("id") or e.get("uuid")
        if mid in seen:
            continue
        seen.add(mid)
        tokens = by_model.setdefault(str(m.get("model") or "unknown"), dict.fromkeys(KINDS, 0))
        for k in KINDS:
            v = m["usage"].get(k)
            tokens[k] += v if isinstance(v, int) else 0
    return {"by_model": by_model, "turns": len(seen), "first": min(times) if times else None,
            "last": max(times) if times else None, "tag": tag}


def step_tag(text):
    m = re.search(r"^\s*\[[a-z]+-step ([^\]]*)\]", str(text or ""), re.M)
    return dict(kv.split("=", 1) for kv in m.group(1).split() if "=" in kv) if m else {}


def role_of(label):
    """A label's role: what kind of step it is, whatever issue, pass or finding it was for."""
    if label.startswith("refute dispute"):
        return "dispute"
    if PASS.match(label):
        return label.split()[0]
    return re.sub(r"\s+", "-", re.sub(r"\s*(#\d+|\b\d+)\b", "", label).strip()) or "unnamed"


def helpers(run, agents):
    """{agent id: [helper agent transcripts]}: the agents a step's agent started, and those they started."""
    parent = {}
    for p in (run.session / "subagents").rglob("agent-*.meta.json"):
        up = read_json(p).get("parentAgentId")
        if up:
            parent[p.name[len("agent-"):-len(".meta.json")]] = (up, p.with_name(p.name[:-len(".meta.json")] + ".jsonl"))
    out = {}
    for a, (up, path) in parent.items():
        hops = 0
        while up not in agents and up in parent and hops < 20:
            up, hops = parent[up][0], hops + 1
        if up in agents and a not in agents:
            out.setdefault(up, []).append(path)
    return out


def steps(run):
    """Every step the run started, in order: what it was, when, what it used, and whether it answered."""
    timed = {}
    for a in dicts(run.meta.get("workflowProgress")):
        start, took = number(a.get("startedAt")), number(a.get("durationMs"))
        if isinstance(a.get("agentId"), str):
            if a.get("cached"):  # replayed on a resume: its times here are the resume's, not its own
                start = took = None
            timed[a["agentId"]] = (start / 1000 if start else None, (start + took) / 1000 if start and took is not None else None,
                                   step_tag(a.get("promptPreview")))
    # By agent: a step begun again on a resume has the key of the one that was stopped, which never answered.
    results = [e for e in run.entries if e.get("type") == "result"]
    answers = {e.get("agentId") or e.get("key"): e.get("result") for e in results}
    began = [e for e in run.entries if e.get("type") == "started" and e.get("agentId")]
    helped = helpers(run, {e["agentId"] for e in began})
    out = []
    for e in began:
        u = usage(run.dir / f"agent-{e['agentId']}.jsonl")
        start, end, tag = timed.get(e["agentId"], (None, None, {}))
        start = start if start is not None else u["first"]
        end = end if end is not None else u["last"]
        label = str(e.get("label") or "")
        result = answers.get(e["agentId"], answers.get(e.get("key")))
        more = [usage(p) for p in helped.get(e["agentId"], [])]
        tag = tag or u["tag"]
        out.append({
            "label": label, "role": role_of(label), "phase": str(e.get("phase") or ""), "agent": e["agentId"],
            "issues": sorted({int(x) for x in ISSUE.findall(label)}),
            "start": start, "end": max(start, end) if start is not None and end is not None else end,
            "answered": result is not None, "turns": u["turns"], "effort": tag.get("effort", ""),
            "tokens_by_model": add_models([u["by_model"], *(x["by_model"] for x in more)]), "helpers": len(more),
            "_result": result, "_tag": tag,
        })
    return out


def add_models(many):
    out = {}
    for by_model in many:
        for m, tokens in by_model.items():
            into = out.setdefault(m, dict.fromkeys(KINDS, 0))
            for k in KINDS:
                into[k] += tokens[k]
    return out


def total(xs):
    out = dict.fromkeys(KINDS, 0)
    for x in xs:
        for tokens in x["tokens_by_model"].values():
            for k in KINDS:
                out[k] += tokens[k]
    return out


# --- time ----------------------------------------------------------------------

def legs(run, xs):
    """When the run went, as [(start, end)]: its run file's word, else its steps'. Steps from before the run file's own
    start are an earlier leg's, one that was stopped and resumed."""
    def over(some):
        return min(x["start"] for x in some), max(x["end"] if x["end"] is not None else x["start"] for x in some)
    xs = [x for x in xs if x["start"] is not None]
    start, took = number(run.meta.get("startTime")), number(run.meta.get("durationMs"))
    if not start or took is None:
        return [over(xs)] if xs else []
    start, end = start / 1000, (start + took) / 1000
    early, late = [x for x in xs if x["start"] < start - SLACK], [x for x in xs if x["start"] >= start - SLACK]
    out = []
    if early:
        a, b = over(early)
        out.append((a, min(b, start)))
    return out + [(min(start, over(late)[0]), max(end, over(late)[1])) if late else (start, end)]


def charge(xs, start, end):
    """Each second from start to end, charged to the step the run was waiting on: walking back from the end, the step
    that ended last before this point, over the time it ran, then the same from where it started. Returns the
    [(step, seconds)] and the seconds no step accounts for; together they are end - start."""
    xs = [x for x in xs if x["start"] is not None and x["end"] is not None and x["end"] > max(x["start"], start)]
    out, idle, t = [], 0.0, end
    while t > start:
        before = [x for x in xs if x["start"] < t]
        if not before:
            idle += t - start
            break
        ended = [x for x in before if x["end"] <= t + SLACK]
        running = [x for x in before if x["end"] > t + SLACK]
        last = max(ended, key=lambda x: x["end"]) if ended else None
        if running and (last is None or last["end"] < t - SLACK):
            # Nothing ended here, so what started here waited on no step: the latest begun of those running has it.
            last = max(running, key=lambda x: x["start"])
        to = min(last["end"], t)
        idle += t - to
        since = max(last["start"], start)
        if to > since:
            out.append((last, to - since))
        t = min(since, to)
    return out, idle


# The steps that review: the change is clean when the last of them ends.
REVIEWING = ("slices", "spec", "standards", "refute", "refute2", "jev", "dispute")


def after_review(rec, at):
    """({gate, ci, landing, other}: seconds, until when): what a round's own time went to from its last review to its
    merge (at), or to the round's end if the owner merged it later. (None, None) when it can't be told: no review, no
    merge, or a round stopped and resumed, whose gap is nobody's."""
    clean = max([s["end"] for s in rec["steps"] if s["role"] in REVIEWING and s["end"] is not None], default=None)
    if clean is None or at is None or rec["legs"] != 1:
        return None, None
    until = max(clean, min(at, rec["ended_at"]))
    out = {"gate": 0.0, "ci": 0.0, "landing": 0.0, "other": 0.0}
    charged, idle = charge(rec["steps"], clean, until)
    for s, secs in charged:
        land = s["role"] in ("land", "draft", "passed", "owner-check")
        out["gate" if s["phase"] == "Gate" else "ci" if s["role"] == "ci" else "landing" if land else "other"] += secs
    out["other"] += idle
    return {k: round(v, 1) for k, v in out.items()}, until


def landed_at(rec):
    """When the workflow merged the round's PR; its end, when no landing step says."""
    return max([s["end"] for s in rec["steps"] if s["role"] == "land" and s["end"] is not None], default=rec["ended_at"])


def new_workflow(rec):
    """Whether this computer's round before this one ran another version of the workflow, or there was none that says."""
    mine, at = rec["version"].get("workflow"), rec["ended_at"]
    if not mine or at is None:
        return False
    before = [k for k in (read_json(p) for p in HISTORY.glob("*.json") if p.stem != rec["batch"])
              if not k.get("imported") and number(k.get("ended_at")) is not None and k["ended_at"] < at]
    last = max(before, key=lambda k: k["ended_at"], default=None)
    return last is None or (last.get("version") or {}).get("workflow") != mine


def overlap(xs):
    """How many of these ran at once, on average over the time any did, and at most."""
    marks = sorted([(x["start"], 1) for x in xs] + [(x["end"], -1) for x in xs])
    busy = work = most = at = 0
    prev = None
    for t, d in marks:
        if at:
            busy += t - prev
            work += at * (t - prev)
        at, prev = at + d, t
        most = max(most, at)
    return {"average": round(work / busy, 2) if busy else 0, "most": most}


# --- findings --------------------------------------------------------------------

def findings(xs):
    """Each pass's findings and what became of each, rebuilt from the steps' answers as workflows/batch.js numbers
    them: a lens's first MAX_FINDINGS, the spec lens's before the standards lens's, the same text at the same line once."""
    groups, first, second, jev, fixed, overruled, disputed = {}, {}, {}, {}, {}, set(), set()
    for x in xs:
        r, label = said(x["_result"]), x["label"]
        if not r:
            continue
        if x["role"] == "fix":
            for i in r.get("fixed") if isinstance(r.get("fixed"), list) else []:
                fixed.setdefault(str(i), True)
            disputed |= {str(d.get("id")) for d in dicts(r.get("not_fixed"))}
            continue
        if x["role"] == "dispute":
            one = label[len("refute dispute"):].strip()
            overruled |= {str(v.get("id")) for v in dicts(r.get("verdicts")) if v.get("refuted")} | ({one} if r.get("refuted") is True else set())
            continue
        m = PASS.match(label)
        if not m:
            continue
        role, group, n = m["role"], m["group"] or "", int(m["n"])
        if role in ("spec", "standards") and isinstance(r.get("findings"), list):
            groups.setdefault((n, group), {})[role] = dicts(r["findings"])[:MAX_FINDINGS]
        elif role in ("refute", "refute2"):
            into = first if role == "refute" else second
            for v in dicts(r.get("verdicts")):
                into[str(v.get("id"))] = v.get("refuted") is True
            if "refuted" in r:
                into[label[len(role) + 1:]] = r["refuted"] is True
        elif role == "jev":
            route = r.get("route") if isinstance(r.get("route"), dict) else r
            jev[label[len("jev "):]] = {"keep": str(route.get("keep") or ""), "kind": str(route.get("kind") or "")}
    out = []
    for (n, group), lenses in sorted(groups.items()):
        distinct = {}
        for lens in ("spec", "standards"):
            for f in lenses.get(lens, []):
                key = (str(f.get("file")), str(f.get("line")), str(f.get("finding") or "").strip().lower())
                distinct.setdefault(key, {"lenses": []})["f"] = f
                if lens not in distinct[key]["lenses"]:
                    distinct[key]["lenses"].append(lens)
        for i, d in enumerate(distinct.values()):
            fid, f = f"{group}{'.' if group else ''}{i} r{n}", d["f"]
            refuted = second.get(fid, False)
            j = jev.get(fid)
            if refuted:
                fate = "refuted"
            elif j and j["keep"] == "no":
                fate = "jev-dropped"
            elif fid in fixed:
                fate = "fixed"
            elif fid in disputed and fid in overruled:
                fate = "disputed"
            else:
                fate = "open"
            out.append({"id": fid, "pass": n, "lenses": d["lenses"], "issue": f.get("issue"), "file": str(f.get("file") or ""),
                        "line": f.get("line"), "finding": str(f.get("finding") or ""), "why": str(f.get("why") or ""),
                        "doubted": first.get(fid, False), "jev": j, "fate": fate})
    return out


def passes(xs, found):
    ns = {int(m["n"]) for x in xs if x["role"] in ("spec", "standards", "slices") and (m := PASS.match(x["label"]))}
    if any(x["label"] == "slices" for x in xs):
        ns.add(1)
    out = []
    for n in sorted(ns):
        mine = [f for f in found if f["pass"] == n]
        out.append({"pass": n, "found": len(mine), "confirmed": sum(f["fate"] not in ("refuted", "jev-dropped") for f in mine)})
    return out


# --- issues ----------------------------------------------------------------------

def order_of(run, xs):
    """{issue: {"blocked_by", "after", "after_migration"}} of the issues the round chose to build: the script's result, or,
    from a version that didn't give it, the scope step's answer and the run's log. after_migration: those of after it
    shares no file with, and only waited its turn for a migration."""
    out = {}
    measured = run.result.get("measured")
    for b in dicts(measured.get("built")) if isinstance(measured, dict) else []:
        if isinstance(b.get("number"), int):
            out[b["number"]] = {"blocked_by": ints(b.get("blocked_by")), "after": ints(b.get("after")), "after_migration": ints(b.get("after_migration"))}
    if out:
        return out
    blocked = {}
    for x in xs:
        if x["role"] in ("scope", "select"):
            blocked.update({c.get("number"): ints(c.get("blocked_by")) for c in dicts(said(x["_result"]).get("order"))})
    after = {}
    for line in run.meta.get("logs") if isinstance(run.meta.get("logs"), list) else []:
        if str(line).startswith("sharing files, built in turn:"):
            for m in re.finditer(r"#(\d+) after ((?:#\d+ ?)+)", str(line)):
                after[int(m.group(1))] = [int(n) for n in ISSUE.findall(m.group(2))]
    for x in xs:
        if x["role"] in ("build", "capacity"):
            for n in x["issues"]:
                out.setdefault(n, {"blocked_by": blocked.get(n, []), "after": after.get(n, []), "after_migration": []})
    return out


def waits(xs, order):
    """{issue: times}: when each was triaged, built and merged, and how long its build waited once it could have
    started: for a blocker, then for an issue it shares files with, then for its migration's turn, then for a build slot,
    then for capacity."""
    by = {}
    for x in xs:
        if x["start"] is None or x["end"] is None:
            continue
        for n in x["issues"]:
            by.setdefault(n, {}).setdefault(x["role"], []).append(x)
    ready = max([x["end"] for x in xs if x["role"] == "integration-branch" and x["end"] is not None], default=None)
    settled = {n: max([x["end"] for k in ("merge", "resolve", "build") for x in roles.get(k, [])], default=None) for n, roles in by.items()}
    out = {}
    for n, roles in by.items():
        triage, build = roles.get("triage", []), roles.get("build", [])
        merge = roles.get("resolve") or roles.get("merge") or []
        t = {"triaged_at": min([x["start"] for x in triage], default=None), "build_started_at": build[0]["start"] if build else None,
             "build_s": sum(x["end"] - x["start"] for x in build) if build else None, "merged_at": merge[-1]["end"] if merge else None}
        asked = roles.get("capacity", []) or build
        if asked and ready is not None:
            begin = asked[0]["start"]
            own = max([x["end"] for k in ("triage", "decide", "ask") for x in roles.get(k, []) if x["end"] <= begin], default=ready)
            at = max(ready, own)
            of = order.get(n, {})
            turn = of.get("after_migration", [])
            for name, ns in (("blocker", of.get("blocked_by", [])), ("shared_files", [k for k in of.get("after", []) if k not in turn]), ("migration", turn)):
                free = max([settled[k] for k in ns if settled.get(k) is not None], default=at)
                t[f"wait_{name}_s"] = max(0, min(free, begin) - at)
                at = max(at, min(free, begin))
            t["wait_slot_s"] = max(0, begin - at)
            t["wait_capacity_s"] = max(0, build[0]["start"] - begin) if build else None
        out[n] = {k: round(v, 1) if v is not None else None for k, v in t.items()}
    return out


# --- the record --------------------------------------------------------------------

def outcome_of(run):
    """A run's own word on its round, in the panel's shape, for a round the panel no longer (or never) held."""
    r = run.result
    return {"outcome": r.get("outcome") or "unfinished", "pr": r.get("pr"), "merged": r.get("merged") or [],
            "stuck": r.get("stuck") or [], "reasons": r.get("reasons") or [], "jev_down": r.get("jev_down")}


def version(run, rnd):
    """What ran: the plugin's commit and workflow_version(), as stamped when the round was recorded, and a digest of the
    workflow script, which tells two versions apart when neither was stamped."""
    script = run.meta.get("script")
    return {"plugin": rnd.get("plugin"), "workflow": rnd.get("workflow"), "script": hashlib.sha256(script.encode()).hexdigest()[:12] if isinstance(script, str) and script else None}


def settings_of(run, rnd, xs):
    measured = run.result.get("measured")
    args = run.meta.get("args")
    out = dict(rnd.get("settings") or {}) if isinstance(rnd.get("settings"), dict) else {}
    tag = next((x["_tag"] for x in xs if x["_tag"].get("parallel", "").isdigit()), {})
    if tag:
        out["parallel"] = int(tag["parallel"])
    for from_ in (args, measured):
        if isinstance(from_, dict):
            out.update({k: from_[k] for k in ("max", "parallel", "land") if from_.get(k) is not None})
    return out


def build(batch, its, rnd=None):
    """The record of a batch from its runs, oldest first, and the panel's round record."""
    last = its[-1]
    rnd = rnd if rnd is not None else outcome_of(last)
    parts, all_steps, charged, idle, seconds, went, begin, end = [], [], [], 0.0, 0.0, 0, None, None
    for r in its:
        xs = steps(r)
        for a, b in legs(r, xs):
            went += 1
            got, gap = charge(xs, a, b)
            charged += got
            idle += gap
            seconds += b - a
            begin, end = min(begin, a) if begin is not None else a, max(end, b) if end is not None else b
        parts.append((r, xs))
        all_steps += xs

    def tally(key):
        out = {}
        for x, s in charged:
            out[x[key]] = out.get(x[key], 0) + s
        return {k: round(v, 1) for k, v in sorted(out.items(), key=lambda kv: -kv[1])}

    merged, stuck = set(ints(rnd.get("merged"))), {x.get("number"): x for x in dicts(rnd.get("stuck"))}
    left = {}
    for r in its:
        for x in dicts(r.result.get("dropped")) + dicts(r.result.get("skipped")):
            if isinstance(x.get("number"), int):
                why = str(x.get("why") or "")
                left.setdefault(x["number"], {"kind": x.get("kind") or left_kind(why), "why": why})
    issues, found = {}, []
    for r, xs in parts:
        order = order_of(r, xs)
        for n, t in waits(xs, order).items():
            issues.setdefault(n, {}).update({k: v for k, v in t.items() if v is not None}, **order.get(n, {}))
        found += findings(xs)
    for n in merged | set(stuck):
        issues.setdefault(n, {})
    rows = []
    for n in sorted(x for x in issues if isinstance(x, int)):
        mine = [x for x in all_steps if n in x["issues"]]
        what = "merged" if n in merged else "stuck" if n in stuck else "left"
        why = stuck[n] if n in stuck else left.get(n, {}) if what == "left" else {}
        rows.append({"issue": n, "outcome": what, "left_kind": why.get("kind") if what == "left" else None, "why": str(why.get("why") or ""),
                     "steps": len(mine), "tokens": total(mine), "models": sorted({m for x in mine for m in x["tokens_by_model"]}), **issues[n]})
    review = last.result.get("review") if isinstance(last.result.get("review"), dict) else None
    confirmed = sum(f["fate"] not in ("refuted", "jev-dropped") for f in found)
    measured = last.result.get("measured") if isinstance(last.result.get("measured"), dict) else {}
    builds = [x for x in all_steps if x["role"] == "build" and x["start"] is not None and x["end"] is not None]
    return {
        "schema": SCHEMA, "batch": batch, "project": PROJECT, "version": version(last, rnd), "settings": settings_of(last, rnd, all_steps),
        "runs": [r.id for r in its], "legs": went,
        # Steps this record knows less about: with any, its times or tokens are short.
        "untimed_steps": sum(x["start"] is None or x["end"] is None for x in all_steps), "unread_steps": sum(not x["turns"] for x in all_steps),
        "outcome": rnd.get("outcome"), "pr": rnd.get("pr"), "reasons": [str(x) for x in rnd.get("reasons") or []],
        "started_at": round(begin, 1) if begin is not None else None, "ended_at": round(end, 1) if end is not None else None,
        "seconds": round(seconds, 1) if begin is not None else None,
        "between_runs_s": round(end - begin - seconds, 1) if begin is not None else None,
        "waited_on": {"phase": tally("phase"), "role": tally("role"), "idle_s": round(idle, 1),
                      "path": [{"label": x["label"], "s": round(s, 1)} for x, s in reversed(charged)] if went == 1 else None},
        "build_parallelism": overlap(builds), "issues": rows,
        "left": [dict(number=n, **v) for n, v in sorted(left.items()) if n not in merged and n not in stuck],
        "passes": passes(all_steps, found), "findings": found,
        # The script counts findings too: False says this reading of the steps disagrees with it.
        "findings_agree": None if review is None or len(its) > 1 else review.get("found") == len(found) and review.get("confirmed") == confirmed,
        "failures": measured.get("failures") if isinstance(measured.get("failures"), dict) else None,
        # Only a round whose Jev didn't answer has it: why, whether it answered since, and how many decisions went to the
        # owner for it.
        **({"jev_down": rnd["jev_down"]} if isinstance(rnd.get("jev_down"), dict) else {}),
        "steps": [{k: round(v, 1) if k in ("start", "end") and v is not None else v for k, v in x.items() if not k.startswith("_")} for x in all_steps],
    }


# --- keeping it ----------------------------------------------------------------------

def kept(batch):
    return read_json(HISTORY / f"{batch}.json") or None


def write(path, data):
    tmp = path.with_name(f".{path.name}.new")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    tmp.replace(path)


def keep(record, its):
    """Writes the record, and first the files it came from: a record can be worked out again, the files can't be."""
    raw = HISTORY / "raw"
    for d in (HISTORY, raw):
        d.mkdir(parents=True, exist_ok=True, mode=0o700)
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as z, tarfile.open(fileobj=z, mode="w") as tar:
        for r in its:
            if r.file.is_file():
                tar.add(r.file, f"{r.id}/run.json")
            for p in sorted(r.dir.iterdir()):
                if p.is_file():
                    tar.add(p, f"{r.id}/{p.name}")
            agents = {e.get("agentId") for e in r.entries if e.get("type") == "started"}
            for paths in helpers(r, agents).values():
                for p in paths:
                    if p.is_file() and p.parent != r.dir:
                        tar.add(p, f"{r.id}/helpers/{p.name}")
    write(raw / f"{record['batch']}.tar.gz", buf.getvalue())
    write(HISTORY / f"{record['batch']}.json", (json.dumps(record, indent=1, sort_keys=True) + "\n").encode())
