"""What the workflow put to the owner, and what came of it (the runbook, Round records: Escalations). An escalation
outlives its round, and the panel's state forgets: a question asked again starts afresh there, one a later triage drops
is deleted, and an answer can be changed. So bin/batch-panel logs each event, and bin/batch-tally works out from the log
one file a round, updated until every escalation in it has ended.

  <state>/escalations.jsonl                 batch-panel's log, one event a line, only added to
  <state>/history/escalations/<batch>.json  {"escalations": [...], "decisions": [...], "builds": {issue: time},
                                             "defects": what came back of it once merged (lib/defects.py)}

  event(name, uid, ...)     adds to the log                  recommended(options, recommendation)  which option that is
  asked()                   {uid: escalation}, the log's      choice(question, text, pick)  what kind of answer it is
  build(record, runs, log)  a round's file                   refresh(file, log)  the same, brought up to date
  merge_of(record, file)    what became of the round's PR    settled(file)  what the round decided without the owner
  differs(batch, n, id, note, on), marks()  the owner would have chosen otherwise: logged, and read back

An escalation is a question (kind question, task, notready or stuck) or a PR left for the owner (kind pr), or a round
that stopped with none (kind round). Its topics say why it went to the owner, in fixed words (TOPICS).
"""
import json
import re
import sys
import time
import zlib

import rounds
from common import STATE

LOG = STATE / "escalations.jsonl"
FILES = rounds.HISTORY / "escalations"
SCHEMA = 1
TOPICS = (
    # Jev's owner topics (lib/jev.json's decision set).
    "policy", "data_migration", "adr_change", "spending_or_terms", "product_direction",
    "decider",             # Jev saw no owner topic: the Decider sent it all the same
    "no-jev",              # the Decider sent it, with no word of Jev's
    "decider-died", "decider-unanswered",
    "task", "nothing-to-build", "stuck",
    "owner-paths", "stacked", "question", "land-off", "problem",  # a PR's, or a stopped round's
    "unknown",             # its Decider's answer is gone
)
# The id workflows/batch.js gives a question the review raises: the batch's (none before it gave one), then its finding's.
REVIEW_ID = re.compile(r"review-(\d{4}-\d{2}-\d{2}-\d+-)?(again\.)?\d+-r\d+(-\d+)?")
OF_KIND = {"task": "task", "notready": "nothing-to-build", "stuck": "stuck"}
PICK = object()  # no pick given: work it out from the text


def flat(s):
    return " ".join(str(s or "").split())


def recommended(options, recommendation):
    """The place of the option the recommendation means, or None: the one marked so, or with the same words, which the
    recommendation may go on from, or the same label ("(b) ..."). Never a guess between two."""
    def only(places):
        return places[0] if len(places) == 1 else None
    def label(s):
        m = re.match(r"\(?([A-Za-z]|\d{1,2})[.):]\s", flat(s))
        return m.group(1).lower() if m else None
    marked = [i for i, o in enumerate(options) if re.search(r"\(recommended\)|^\s*as recommended\b", str(o), re.I)]
    if marked:
        return only(marked)
    if not flat(recommendation):
        return None
    means = flat(recommendation).lower()
    for same in (lambda o: o == means, lambda o: o and means.startswith(o.rstrip(".")) and means[len(o.rstrip(".")):][:1] in tuple(".,:;")):
        places = [i for i, o in enumerate(options) if same(flat(o).lower())]
        if places:
            return only(places)
    return only([i for i, o in enumerate(options) if label(o) and label(o) == label(recommendation)])


def choice(q, text, pick=PICK):
    """(choice, noted): recommended, option (another one), own (the owner's own words), done (a task) or unknown (an
    option, with no telling whether the recommendation meant it), and whether a note came with it. pick is the option's place, "recommendation" for one that isn't among the options, or None for
    none; not given, it is read from the text, which the page starts with the option picked."""
    text, options = flat(text), [flat(o) for o in q.get("options") or []]
    if q.get("kind") == "task":
        return "done", text.rstrip(".") != "Done"
    means = flat(q.get("recommendation"))
    if pick is PICK:
        starts = [(len(o), i) for i, o in enumerate(options) if o and (text == o or text.startswith(o + ". "))]
        said = bool(means) and (text == means or text.startswith(means + ". "))
        pick = "recommendation" if said and means not in options else max(starts)[1] if starts else None
    if isinstance(pick, int) and not isinstance(pick, bool) and 0 <= pick < len(options):
        # A recommendation that matches no option for certain may still be the one picked.
        other = "unknown" if means and q.get("recommended") is None else "option"
        return "recommended" if pick == q.get("recommended") else other, text != options[pick]
    if pick == "recommendation" and means:
        return "recommended", text != means
    return "own", False


# --- the log ---------------------------------------------------------------------

ASKED = ("issue", "id", "kind", "question", "options", "recommendation", "recommended", "why", "batch")


def event(name, uid, at=None, **more):
    """Adds one event, and says whether it could. The log is for measuring: one it can't write never stops an answer."""
    try:
        LOG.parent.mkdir(parents=True, exist_ok=True)
        new = not LOG.exists()
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps({"event": name, "uid": uid, "at": int(time.time()) if at is None else at, **more}, sort_keys=True) + "\n")
        if new:
            LOG.chmod(0o600)
        return True
    except OSError as e:
        sys.stderr.write(f"batch: {LOG.name} wasn't written: {e}\n")
        return False


def differs(batch, n, i, note, on):
    """The owner's mark on a settled decision, or its taking back. It measures, and changes nothing that was built."""
    return event("differs", None, batch=batch, issue=n, id=i, note=note if on else "", on=on)


def marks():
    """{(batch, issue, id): the last mark or taking back}."""
    return {(e.get("batch"), e.get("issue"), e.get("id")): e for e in rounds.read_jsonl(LOG) if e.get("event") == "differs"}


def short(i):
    """A question's id without the batch's: what its round knows it by."""
    return re.sub(r"^review-\d{4}-\d{2}-\d{2}-\d+-", "review-", str(i))


def settled(f):
    return [d for d in f["decisions"] if d["outcome"] == "settled"]


def before(n, q):
    """The number of a question asked before there was a log: the same however often it is read."""
    return f"{n}.{q.get('asked_at')}.{zlib.crc32(str(q.get('id')).encode()):08x}"


def fresh(uid, at, q):
    q = {k: q.get(k) for k in ASKED}
    if q["recommended"] is None:
        q["recommended"] = recommended(q["options"] or [], q["recommendation"])
    return {**q, "uid": uid, "asked_at": at, "asked_again": [], "ended_at": None, "outcome": "open", "choice": None, "noted": False,
            "changed": False, "answer": ""}


def asked(panels=()):
    """Every question asked, as its events leave it; and those of before the log, as the panel's state has them, and
    each other panel.json given (an earlier copy of the workflow's)."""
    out = {}
    for e in rounds.read_jsonl(LOG):
        uid, name, at = e.get("uid"), e.get("event"), e.get("at")
        if name == "asked":
            out[uid] = fresh(uid, at, e)
            continue
        q = out.get(uid)
        if not q:
            continue
        if name == "asked-again":
            q["asked_again"].append(e.get("batch"))
            q.update({k: e[k] for k in ("question", "options", "recommendation", "recommended", "why") if k in e})
        elif name == "answered":
            if q["outcome"] == "answered":
                q["changed"] = True
            else:
                q.update(outcome="answered", ended_at=at)
            q.update({k: e.get(k) for k in ("answer", "choice", "noted")})
        elif name in ("withdrawn", "skipped") and q["outcome"] == "open":
            q.update(outcome=name, ended_at=at)
        elif name == "back" and q["outcome"] == "skipped":
            q.update(outcome="open", ended_at=None)
    states = [rounds.read_json(p).get("issues") for p in (STATE / "panel.json", *panels)]
    for n, it in [x for issues in states if isinstance(issues, dict) for x in issues.items() if isinstance(x[1], dict)]:
        for q in rounds.dicts(it.get("questions")):
            if q.get("uid") or not str(n).isdigit():
                continue
            uid = before(n, q)
            if uid in out:
                continue
            e = out[uid] = fresh(uid, q.get("asked_at"), {**q, "issue": int(n)})
            if q.get("answer"):
                picked, noted = choice(e, q["answer"])
                e.update(outcome="answered", ended_at=q.get("answered_at"), answer=q["answer"], choice=picked, noted=noted)
            elif it.get("skipped"):
                e.update(outcome="skipped")
    return out


# --- a round's file ----------------------------------------------------------------

def answers(run):
    """[(label, answer or None)] of the run's steps, in the order they started."""
    results = {e.get("agentId") or e.get("key"): e.get("result") for e in run.entries if e.get("type") == "result"}
    return [(str(e.get("label") or ""), results.get(e.get("agentId"), results.get(e.get("key")))) for e in run.entries if e.get("type") == "started"]


def scores(route):
    """Jev's probability for each topic, from the route a Decider relays: its scores, or, before batch-jev gave them,
    the answers some Deciders passed on."""
    route = route if isinstance(route, dict) else {}
    out = {}
    for k, v in (route.get("scores") or route.get("answers") or {}).items() if isinstance(route.get("scores") or route.get("answers") or {}, dict) else []:
        v = v.get("noul") if isinstance(v, dict) else v
        if rounds.number(v) is not None:
            out[str(k)] = round(v, 2)
    return out


def decisions(its):
    """Each open choice the round's triage or its review found, and what the Decider did with it: settled, escalated,
    unanswered, or died. The last word on each counts: an issue answered in time is triaged again. With Jev off, or down
    for the whole round, the workflow sends the owner what the Decider settled (measured, jev false); with no word of
    Jev's for some of its Deciders, those decisions alone (without_jev). With BATCH_SETTLE_TOPICS on, its result says what
    it ruled on each decision the Decider settled (measured, rulings): one the setting settled has it as `setting`, as the
    owner sets it (BATCH_SETTLE_TOPICS=product_direction), with its topic, and one it sent to the owner was escalated."""
    out, choices, raised = {}, {}, {}
    for run in its:
        measured = run.result.get("measured")
        measured = measured if isinstance(measured, dict) else {}
        no_jev = measured.get("jev") is False
        without = {(x.get("number"), short(x.get("id"))) for x in rounds.dicts(measured.get("without_jev"))}
        rulings = {(x.get("number"), short(x.get("id"))): x for x in rounds.dicts(measured.get("rulings"))}
        for label, r in answers(run):
            fix = re.fullmatch(r"fix r(\d+)", label)
            if fix:
                # What the pass's fixer may not decide, under the ids the workflow gives it.
                raised[fix.group(1)] = [(u.get("issue"), "review-" + re.sub(r"[^\w.-]+", "-", str(u.get("id")), flags=re.A), u)
                                        for u in rounds.dicts((r if isinstance(r, dict) else {}).get("undecided"))]
                continue
            m = re.fullmatch(r"(triage|decide) #(\d+)(?: r(\d+))?", label)
            if not m:
                continue
            n, r = int(m.group(2)), r if isinstance(r, dict) else None
            if m.group(1) == "triage":
                choices[n] = {str(d.get("id")): d for d in rounds.dicts((r or {}).get("decisions")) if d.get("kind") != "task"}
                continue
            settled = {short(d.get("id")): d for d in rounds.dicts((r or {}).get("settled"))}
            sent = {short(d.get("id")): d for d in rounds.dicts((r or {}).get("escalate"))}
            back = [i for i in settled if no_jev or (n, i) in without or rulings.get((n, i), {}).get("by") == "owner"]
            sent = {**{i: settled.pop(i) for i in back}, **sent}
            jev = {short(i): v for i, v in r["jev"].items()} if not no_jev and r and isinstance(r.get("jev"), dict) else {}
            # A review's Decider is asked only what that pass raised, never triage's choices again.
            put = {i: u for k, i, u in raised.get(m.group(3), []) if k == n} if m.group(3) else choices.get(n, {})
            for i in {**put, **settled, **sent}:
                # A Decider without Jev may say so here, in words of its own: only a route has a list of why.
                route = jev.get(i) if (n, i) not in without and isinstance(jev.get(i), dict) and isinstance(jev[i].get("why"), list) else None
                what = "died" if r is None else "escalated" if i in sent else "settled" if i in settled else "unanswered"
                setting = rulings.get((n, i), {}).get("setting") if what == "settled" else None
                if what == "died":
                    topics = ["decider-died"]
                elif what == "unanswered":
                    topics = ["decider-unanswered"]
                elif what == "settled" and not setting:
                    topics = []
                else:
                    topics = ["no-jev"] if route is None else [t for t in route["why"] if t in TOPICS] or ["decider"]
                d = settled.get(i) or {}
                out[(n, i)] = {"issue": n, "id": str((settled.get(i) or sent.get(i) or {}).get("id") or i), "outcome": what, "topics": topics, "scores": scores(route),
                               "sources_settle": (route or {}).get("sources_settle"), "question": str((put.get(i) or sent.get(i) or {}).get("question") or ""),
                               "answer": str(d.get("answer") or ""), "sources": [str(s) for s in d.get("sources") or []] if isinstance(d.get("sources"), list) else [],
                               **({"setting": str(setting)} if setting else {})}
    return [out[k] for k in sorted(out)]


def held(record, its):
    """The PR the round left for the owner, or the stop it came to, as an escalation; None when it left neither."""
    what, pr = record.get("outcome"), record.get("pr")
    if what not in ("escalated", "clean", "failed"):
        return None
    measured = its[-1].result.get("measured")
    topics = [t for t in measured.get("held") or [] if t in TOPICS] if isinstance(measured, dict) else []
    if not topics and what == "escalated":
        # A version that gave no kinds: its reasons' words.
        topics = sorted({"owner-paths" if x.startswith("touches the owner's") else "stacked" if x.startswith("stacked on") else "problem"
                         for x in record["reasons"]}) or ["problem"]
    topics = list(dict.fromkeys(topics)) or ["problem" if what == "failed" else "land-off"]
    out = {"uid": f"pr{pr}" if pr else "round", "kind": "pr" if pr else "round", "pr": pr, "batch": record["batch"], "topics": topics,
           "asked_at": record["ended_at"], "asked_again": [], "ended_at": None, "outcome": "open", "choice": None}
    return out if pr else {**out, "outcome": "stopped", "ended_at": record["ended_at"]}


def build(record, its, log, marked=None, before=None):
    """The round's file. before: the one from before the round went on (resumed, or run again), whose escalations and what
    was sent of them stay: a stop the owner had it resumed from is still one that came to them."""
    pr = held(record, its)
    f = {"schema": SCHEMA, "batch": record["batch"], "ended_at": record["ended_at"], "project": record["project"], "version": record["version"], "imported": bool(record.get("imported")),
         "decisions": decisions(its), "builds": {str(i["issue"]): i["build_started_at"] for i in record["issues"] if i.get("build_started_at")},
         "escalations": [pr] if pr else []}
    if before:
        had = {e["uid"]: e for e in before["escalations"]}
        if pr and pr["uid"] in had:
            old = had[pr["uid"]]
            # A PR merged or closed since it was left stays so, and one already there was left when it first was.
            f["escalations"] = [{**pr, "asked_at": old["asked_at"], **({k: old[k] for k in ("outcome", "ended_at")} if pr["kind"] == "pr" else {}),
                                 **({"sent": old["sent"]} if "sent" in old else {})}]
        f["escalations"] = [e for uid, e in had.items() if not pr or uid != pr["uid"]] + f["escalations"]
        f.update({k: before[k] for k in ("defects", "differs_sent") if k in before})
    return refresh(f, log, marked)


def refresh(f, log, marked=None):
    """The file with the round's questions, and the owner's marks, as the log has them now; what the log doesn't have
    stays as it was."""
    decided = []
    for d in f["decisions"]:
        m = (marked or {}).get((f["batch"], d["issue"], d["id"])) if d["outcome"] == "settled" else None
        if m:
            d = {k: v for k, v in d.items() if k != "differs"}
            if m.get("on"):
                d["differs"] = {"at": m.get("at"), "note": str(m.get("note") or "")}
        decided.append(d)
    had = {e["uid"]: e for e in f["escalations"]}
    known = {(d["issue"], short(d["id"])): d for d in f["decisions"]}
    out = dict(had)
    for uid, q in log.items():
        if q["batch"] != f["batch"]:
            continue
        # An answered id asked again gets a number after it on the panel (D1-2).
        i = short(q["id"])
        d = known.get((q["issue"], i)) or known.get((q["issue"], re.sub(r"-\d+$", "", i))) or {}
        built = f["builds"].get(str(q["issue"]))
        e = {**q, "topics": [OF_KIND[q["kind"]]] if q["kind"] in OF_KIND else d.get("topics") or ["unknown"], "scores": d.get("scores") or {},
             "sources_settle": d.get("sources_settle"),
             # Answered in time for the round that asked: its build started after, or, for a question of the review's,
             # which comes once all is built, the round ended after.
             "joined": bool(q["outcome"] == "answered" and q["ended_at"] and (
                 (f.get("ended_at") or 0) >= q["ended_at"] if REVIEW_ID.fullmatch(str(q["id"])) else built and built >= q["ended_at"]))}
        if "sent" in had.get(uid, {}):
            e["sent"] = had[uid]["sent"]
        out[uid] = e
    return {**f, "decisions": decided, "escalations": list(out.values())}


def merge_of(rec, esc):
    """(merged, waiting, closed or none; when; by whom): what became of the round's PR."""
    pr = next((e for e in (esc or {}).get("escalations", []) if e["kind"] == "pr"), None)
    if rec["outcome"] == "merged":
        return "merged", rounds.landed_at(rec), "workflow"
    if pr and pr["outcome"] in ("merged", "closed"):
        return pr["outcome"], pr["ended_at"], "owner"
    return ("waiting", None, None) if rec.get("pr") else ("none", None, None)


def path(batch):
    return FILES / f"{batch}.json"


def load(batch):
    f = rounds.read_json(path(batch))
    return f if f.get("schema") == SCHEMA else None


def save(f):
    """Writes the file when it changed."""
    data = (json.dumps(f, indent=1, sort_keys=True) + "\n").encode()
    p = path(f["batch"])
    if p.is_file() and p.read_bytes() == data:
        return False
    FILES.mkdir(parents=True, exist_ok=True, mode=0o700)
    rounds.write(p, data)
    return True


def counts(f):
    """For the round's batch_run record: what it asked, by kind, and what became of its open choices."""
    out = {"asked": {}, "decisions": {}}
    for e in f["escalations"]:
        out["asked"][e["kind"]] = out["asked"].get(e["kind"], 0) + 1
    for d in f["decisions"]:
        out["decisions"][d["outcome"]] = out["decisions"].get(d["outcome"], 0) + 1
    return out


def ran(f):
    return {"batch": f["batch"], "plugin": f["version"]["plugin"], "workflow": f["version"].get("workflow"), "script": f["version"]["script"]}


def marked_issues(f):
    """The issue of each settled decision the owner marked: one twice for two."""
    return sorted(d["issue"] for d in settled(f) if d.get("differs"))


def differs_telemetry(f):
    """The round's marks, in counts and issue numbers: never a decision's id, its words or the owner's note."""
    at = [d["differs"]["at"] for d in settled(f) if d.get("differs")]
    return {**ran(f), "settled": len(settled(f)), "differs": len(at), "issues": marked_issues(f), "ended_at": max(at, default=None)}


def defect_telemetry(f, x):
    """One escaped defect, in numbers and fixed words. Its kind goes as defect: `kind` is the record's own."""
    return {**ran(f), "defect": x["kind"], "issue": x["issue"], "pr": x["pr"], "by": x["by"], "merged_at": f["defects"]["merged_at"],
            "ended_at": x["at"], "after_s": round(x["at"] - f["defects"]["merged_at"], 1)}


def telemetry_of(f, e):
    """An escalation that ended, in numbers, ids and fixed words: never its question, options or answer, nor its id on
    the panel, which an agent words. Its kind goes as asked_kind: `kind` is the record's own (lib/telemetry.py)."""
    num = rounds.number
    return {**ran(f), "escalation": e["uid"], "asked_kind": e["kind"],
            "topics": ",".join(e["topics"]), "issue": e.get("issue"), "pr": e.get("pr"), "outcome": e["outcome"], "choice": e["choice"],
            "had_recommendation": bool(flat(e.get("recommendation"))) or e.get("recommended") is not None, "options": len(e.get("options") or []),
            "noted": bool(e.get("noted")), "changed": bool(e.get("changed")), "joined": bool(e.get("joined")), "asked_again": len(e["asked_again"]),
            "asked_at": e["asked_at"], "ended_at": e["ended_at"],
            "wait_s": round(e["ended_at"] - e["asked_at"], 1) if num(e["ended_at"]) is not None and num(e["asked_at"]) is not None else None,
            "scores": {k: v for k, v in (e.get("scores") or {}).items() if re.fullmatch(r"[a-z_]{1,40}", k)}, "sources_settle": e.get("sources_settle")}
