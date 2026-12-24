"""The retro's arithmetic (the runbook, Retro), worked out from the round records alone (lib/rounds.py,
lib/escalations.py). bin/batch-retro is its command.

  report()         what the agent reads: figures, ids and fixed words, never a question's, a finding's or an answer's
  done(proposals)  keeps what the owner said of a retro's proposals, with the figure each is to move
  due()            how many rounds ended here since the last retro

Rounds are compared inside a group: one version of the workflow (version_key), one set of settings. What is left out of
the figures is counted, with why. A round merged only when its PR reached the default branch: an issue's own `merged`
says no more than that it is on the integration branch.
"""
import hashlib
import json
import re
import statistics
import time

import defects
import escalations
import rounds
from common import STATE, setting

BASELINE = 5       # rounds that merged something, before anything is proposed (GLOSSARY.md, Baseline)
MOST_PROPOSALS = 3
KEPT = STATE / "retros.json"
# The only topics that may ever be settled without the owner, and what it takes to propose one: this many questions
# answered that went to them for that topic alone, this share of them by the recommendation as it stood.
MAY_SETTLE = ("product_direction", "adr_change")
SETTLE_ANSWERS, SETTLE_SHARE = 10, 0.9
FIGURES = {
    "round_s": "a round's time, seconds (median)",
    "issues_per_round": "issues merged by a round that merged (average)",
    "passes_per_round": "review passes (average)",
    "parallel_builds": "builds at once, while any ran (median)",
    "merge_s": "reviewed clean to merged, seconds (median)",
    "merge_machine_s": "  of it the workflow's: gate, CI, landing (median)",
    "merge_owner_s": "  of it the owner's (median)",
    "lead_s": "an issue's first triage to its merge, seconds, over every round it was in (median)",
    "escalations_per_issue": "what went to the owner, for each issue a round took up",
    "owner_held_share": "the share of rounds with a PR that the owner had to merge or close",
    "refuted_share": "the share of findings that refuting removed",
    "escaped_per_issue": "escaped defects for each merged issue, over the rounds merged at least 14 days ago alone",
    "differs_share": "the share of decisions settled without the owner that they marked as ones they'd have made differently (marking is optional: at least this many)",
    **{f"{k}_per_issue": f"{k.replace('_', ' ')} for each merged issue, rounds that merged nothing counted, rounds still waiting not" for k in rounds.KINDS},
}
JUDGING = ("triage", "decide", "build", "spec", "standards", "refute", "refute2", "fix")  # the roles whose model shapes a round's work
# A topic put in BATCH_SETTLE_TOPICS: proposed as settle alone, which asks for the evidence above.
SETS_TOPIC = re.compile(r"\bBATCH_SETTLE_TOPICS\s*=\s*[\"']?\w")
KINDS = ("setting", "run", "plugin", "settle")  # run: an argument of /batch:batch, which has no setting
# The workflow's own guardrails, which no retro proposes to change: whose paths are the owner's, and what must pass.
GUARDRAILS = re.compile(r"\b(BATCH_OWNER_PATHS|BATCH_GATE|BATCH_PR_GATE|BATCH_PREFLIGHT|BATCH_BUILDER_DENY|BATCH_SKIP_LABELS)\b")


def mid(xs, places=1):
    xs = [x for x in xs if x is not None]
    return round(statistics.median(xs), places) if xs else None


def ratio(a, b, places=2):
    return round(a / b, places) if b else None


def tokens_of(steps):
    return rounds.total(steps)


# --- the rounds --------------------------------------------------------------------

def load():
    """[(record, escalations file or None, here)]: this computer's, and those batch-bucket brought down; oldest first."""
    out = {}
    here = [(p, escalations.path(p.stem), True) for p in rounds.HISTORY.glob("*.json")]
    for p, e, mine in here + [(p, p.with_name("escalations.json"), False) for p in rounds.HISTORY.glob("bucket/*/*/round.json")]:
        rec = rounds.read_json(p)
        if rec.get("schema") != rounds.SCHEMA or not isinstance(rec.get("batch"), str):
            continue
        esc = rounds.read_json(e)
        out.setdefault((rec["batch"], (rec.get("runs") or [""])[0]), (rec, esc if esc.get("schema") == escalations.SCHEMA else None, mine))
    return sorted(out.values(), key=lambda x: (x[0].get("ended_at") or 0, x[0]["batch"]))


def version_key(v):
    return v.get("workflow") or v.get("plugin"), v.get("script")


def group_of(rec):
    key = json.dumps([version_key(rec.get("version") or {}), rec.get("settings") or {}], sort_keys=True)
    return hashlib.sha256(key.encode()).hexdigest()[:8]


def unfit(rec):
    """Why a round's figures can't be compared, or None."""
    if rec.get("imported"):
        return "imported"
    if rec.get("untimed_steps") or rec.get("unread_steps") or rec.get("seconds") is None:
        return "incomplete"
    return "findings-miscounted" if rec.get("findings_agree") is False else None


def merge_split(rec, at, by):
    """The time from the round's last review to its merge, by what it went to. None when it can't be told."""
    machine, until = rounds.after_review(rec, at)
    if machine is None:
        return None
    return {**{f"{k}_s": v for k, v in machine.items()}, "owner_s": round(max(0.0, at - until), 1) if by == "owner" else 0.0}


def row(rec, esc, here):
    """One round's own figures."""
    what, at, by = escalations.merge_of(rec, esc)
    split = merge_split(rec, at, by) if what == "merged" else None
    machine = round(sum(v for k, v in split.items() if k != "owner_s"), 1) if split else None
    return {
        "batch": rec["batch"], "here": here, "outcome": rec["outcome"], "pr": what, "by": by, "merged_at": at, "ended_at": rec["ended_at"],
        "issues": len(rec["issues"]), "issues_merged": sum(i["outcome"] == "merged" for i in rec["issues"]) if what == "merged" else 0,
        "round_s": rec["seconds"], "phase_s": rec["waited_on"]["phase"], "passes": len(rec["passes"]), "findings": len(rec["findings"]),
        "parallel_builds": rec["build_parallelism"]["average"] or None, "merge_s": round(machine + split["owner_s"], 1) if split else None,
        "merge_machine_s": machine, "merge_split": split,
        # What went to the owner isn't known of a round kept before that was.
        "escalations": len(esc["escalations"]) if esc else None, "settled": len(escalations.settled(esc)) if esc else None, "differs": len(escalations.marked_issues(esc)) if esc else None,
        # None: never read. What came back of a round can still grow until 14 days after it merged.
        "escaped": [{k: x[k] for k in ("kind", "issue", "pr", "by")} for x in esc["defects"]["found"]] if what == "merged" and esc and (esc.get("defects") or {}).get("read_at") is not None else None,
        "escaped_final": what == "merged" and bool(esc) and defects.over(esc.get("defects")), "tokens": tokens_of(rec["steps"]),
    }


def leads(every):
    """{batch, run: [seconds]}: each merged issue's time from its first triage, in whatever round, to its merge."""
    first = {}
    for rec, _, _ in every:
        for i in rec["issues"]:
            if i.get("triaged_at") is not None:
                first[i["issue"]] = min(first.get(i["issue"], i["triaged_at"]), i["triaged_at"])
    out = {}
    for rec, esc, _ in every:
        what, at, _ = escalations.merge_of(rec, esc)
        if what == "merged" and at is not None:
            out[(rec["batch"], rec["runs"][0])] = [at - first[i["issue"]] for i in rec["issues"] if i["outcome"] == "merged" and i["issue"] in first]
    return out


def figures(some, lead):
    """FIGURES over these rounds, [(record, escalations, here)], and how many there were."""
    rows = [row(*x) for x in some]
    merged = [r for r in rows if r["pr"] == "merged"]
    issues, known = sum(r["issues_merged"] for r in merged), [r for r in rows if r["escalations"] is not None]
    found = [f for rec, _, _ in some for f in rec["findings"]]
    with_pr = [r for r in rows if r["pr"] != "none"]
    # A round whose PR still waits has spent its tokens and merged nothing yet: counted, it would make the newest rounds
    # look dear.
    settled = [r for r in rows if r["pr"] != "waiting"]
    final, back = [r for r in merged if r["escaped_final"]], [x for r in merged for x in r["escaped"] or []]
    out = {
        "round_s": mid([r["round_s"] for r in merged]), "issues_per_round": ratio(issues, len(merged)),
        "passes_per_round": ratio(sum(r["passes"] for r in merged), len(merged)), "parallel_builds": mid([r["parallel_builds"] for r in merged], 2),
        "merge_s": mid([r["merge_s"] for r in merged]), "merge_machine_s": mid([r["merge_machine_s"] for r in merged]),
        "merge_owner_s": mid([r["merge_split"]["owner_s"] for r in merged if r["merge_split"]]),
        "lead_s": mid([s for rec, _, _ in some for s in lead.get((rec["batch"], rec["runs"][0]), [])]),
        "escalations_per_issue": ratio(sum(r["escalations"] for r in known), sum(r["issues"] for r in known)),
        "owner_held_share": ratio(sum(r["outcome"] != "merged" for r in with_pr), len(with_pr)),
        "refuted_share": ratio(sum(f["fate"] == "refuted" for f in found), len(found), 3),
        "escaped_per_issue": ratio(sum(len(r["escaped"]) for r in final), sum(r["issues_merged"] for r in final)),
        "differs_share": ratio(sum(r["differs"] for r in known), sum(r["settled"] for r in known), 3),
        **{f"{k}_per_issue": ratio(sum(r["tokens"][k] for r in settled), issues, 0) for k in rounds.KINDS},
    }
    return {"rounds": len(rows), "merged_rounds": len(merged), "waiting_rounds": sum(r["pr"] == "waiting" for r in rows), "issues_merged": issues,
            "figures": out,
            # Of every merged round, those still inside their 14 days included: more can come of these.
            "escaped_defects": {**{k: sum(x["kind"] == k for x in back) for k in defects.KINDS}, "final_rounds": len(final),
                                "still_watched_rounds": sum(r["escaped"] is not None and not r["escaped_final"] for r in merged),
                                "unread_rounds": sum(r["escaped"] is None for r in merged)}}


# --- where it went --------------------------------------------------------------------

def add(into, key, **more):
    to = into.setdefault(key, {})
    for k, v in more.items():
        to[k] = to.get(k, 0) + v


def spent(recs):
    """Time by what the rounds waited on, tokens by role and by model, build waits, issues left out, failures."""
    phase, role, models, waits, left, failures = {}, {}, {}, {}, {}, {}
    for rec in recs:
        for k, v in rec["waited_on"]["phase"].items():
            phase[k] = phase.get(k, 0) + v
        for k, v in rec["waited_on"]["role"].items():
            add(role, k, waited_s=v)
        for s in rec["steps"]:
            add(role, s["role"], steps=1, died=int(not s["answered"]), helpers=s.get("helpers") or 0, **tokens_of([s]))
            for m, t in s["tokens_by_model"].items():
                add(models, m, **t)
        for i in rec["issues"]:
            for k in ("wait_blocker_s", "wait_shared_files_s", "wait_slot_s", "wait_capacity_s"):
                waits[k] = waits.get(k, 0) + (i.get(k) or 0)
        for x in rec["left"]:
            left[x["kind"] or "unknown"] = left.get(x["kind"] or "unknown", 0) + 1
        for name, n in (rec["failures"] or {}).items():
            kind = str(name).split(" ")[0]  # the rest can hold a file's name
            failures[kind] = failures.get(kind, 0) + (n if isinstance(n, int) else 0)
    total = sum(rec["seconds"] for rec in recs)
    by_role = {k: {"waited_s": 0.0, "steps": 0, "died": 0, "helpers": 0, **dict.fromkeys(rounds.KINDS, 0), **v} for k, v in role.items()}
    return {
        "waited_s": {k: round(v, 1) for k, v in sorted(phase.items(), key=lambda kv: -kv[1])}, "idle_s": round(sum(r["waited_on"]["idle_s"] for r in recs), 1),
        "rounds_s": round(total, 1), "by_role": {k: {**v, "waited_s": round(v["waited_s"], 1)} for k, v in sorted(by_role.items(), key=lambda kv: -kv[1]["waited_s"])},
        "by_model": models, "build_waits_s": {k: round(v, 1) for k, v in waits.items()}, "left_out": left, "failures": failures,
    }


def refuting(recs):
    """What refuting removed and what it cost, beside what fixing costs."""
    found = [f for rec in recs for f in rec["findings"]]
    fate = {k: sum(f["fate"] == k for f in found) for k in ("refuted", "jev-dropped", "fixed", "disputed", "open")}
    lens = {}
    for f in found:
        for x in f["lenses"]:
            add(lens, x, found=1, **{f["fate"]: 1})

    def cost(roles, n):
        mine = [s for rec in recs for s in rec["steps"] if s["role"] in roles]
        t, waited = tokens_of(mine), sum(rec["waited_on"]["role"].get(r, 0) for rec in recs for r in roles)
        return {"steps": len(mine), "waited_s": round(waited, 1), **t, "each": {"waited_s": ratio(waited, n, 1), **{k: ratio(v, n, 0) for k, v in t.items()}}}
    return {
        "findings": len(found), "fates": fate, "by_lens": lens,
        # What the first refuter would have removed, by what became of it: of those the second kept, only a `fixed` one is
        # a find it saved. A `disputed` one was no defect after all.
        "doubted": {"all": sum(f["doubted"] for f in found), **{k: sum(f["doubted"] and f["fate"] == k for f in found) for k in fate}},
        "refuting": cost(("refute", "refute2"), fate["refuted"]),  # each: for each finding removed
        "fixing": cost(("fix",), fate["fixed"]),                   # each: for each finding fixed
    }


def owner(some):
    """What went to the owner, by topic; what came of it; and which topics might be settled without them."""
    out = {"unknown_rounds": sum(esc is None for _, esc, _ in some), "topics": {}, "decisions": {}, "settle": {}}
    every = [(rec, e) for rec, esc, _ in some if esc for e in esc["escalations"]]
    waits = {}
    for _, e in every:
        for t in e["topics"]:
            add(out["topics"], t, **{"asked": 1, e["outcome"]: 1, "noted": int(bool(e.get("noted"))), "changed": int(bool(e.get("changed"))),
                                     "in_time": int(bool(e.get("joined")))}, **({e["choice"]: 1} if e.get("choice") else {}))
            if e["ended_at"] is not None and e["asked_at"] is not None and e["outcome"] in ("answered", "merged", "closed"):
                waits.setdefault(t, []).append(e["ended_at"] - e["asked_at"])
    for t, v in out["topics"].items():
        v["wait_s"] = mid(waits.get(t, []))
    for _, esc, _ in some:
        for d in (esc or {}).get("decisions", []):
            out["decisions"][d["outcome"]] = out["decisions"].get(d["outcome"], 0) + 1
    out["settled_differs"] = sum(len(escalations.marked_issues(esc)) for _, esc, _ in some if esc)
    # Those BATCH_SETTLE_TOPICS settled, apart from those the Decider settled without it.
    alone = [d for _, esc, _ in some if esc for d in escalations.settled(esc)]
    out["settled_by"] = {}
    for who, mine in (("decider", [d for d in alone if not d.get("setting")]), ("setting", [d for d in alone if d.get("setting")])):
        marked = sum(bool(d.get("differs")) for d in mine)
        out["settled_by"][who] = {"settled": len(mine), "differs": marked, "share": ratio(marked, len(mine), 3)}
    for t in MAY_SETTLE:
        # Only a question with no other topic: one that also touches a policy is the owner's whatever else it is.
        mine = [e for _, e in every if e["kind"] == "question" and e["topics"] == [t] and e["outcome"] == "answered"]
        plain = sum(e["choice"] == "recommended" and not e.get("noted") and not e.get("changed") for e in mine)
        out["settle"][t] = {"answered": len(mine), "as_recommended": plain, "share": ratio(plain, len(mine)),
                            "enough": len(mine) >= SETTLE_ANSWERS and plain >= SETTLE_SHARE * len(mine)}
    return out


# --- the report ------------------------------------------------------------------------

def models_of(some):
    """{role: [model ids]} of the steps that judge or write, their helpers' included: what an alias stood for then."""
    out = {}
    for rec, _, _ in some:
        for s in rec["steps"]:
            if s["role"] in JUDGING:
                out.setdefault(s["role"], set()).update(s["tokens_by_model"])
    return {k: sorted(v) for k, v in sorted(out.items()) if v}


def windows(some, lead):
    """The baseline, up to the fifth round that merged, and the rounds after it."""
    n, cut = 0, None
    for at, x in enumerate(some):
        n += escalations.merge_of(x[0], x[1])[0] == "merged" and row(*x)["issues_merged"] > 0
        if n == BASELINE:
            cut = at + 1
            break
    if cut is None:
        return {"baseline": None, "later": None, "merged_so_far": n, "needed": BASELINE}
    base, later = figures(some[:cut], lead), figures(some[cut:], lead) if some[cut:] else None
    out = {"baseline": base, "later": later, "merged_so_far": n, "needed": BASELINE}
    base["models"] = models_of(some[:cut])
    if later:
        later["models"] = models_of(some[cut:])
        # A model that changed between the two is as good a reason for a difference as anything else that did.
        out["models_differ"] = [k for k, v in base["models"].items() if later["models"].get(k, v) != v]
        # A change means little over a few rounds: enough is as many as the baseline has.
        out["later_enough"] = later["merged_rounds"] >= BASELINE
        out["change_pct"] = {k: round(100 * (later["figures"][k] - v) / v, 1) for k, v in base["figures"].items() if v and later["figures"][k] is not None}
        out["rose_from_zero"] = {k: later["figures"][k] for k, v in base["figures"].items() if v == 0 and later["figures"][k]}
    return out


def grouped(every):
    out = {}
    for x in every:
        if unfit(x[0]) is None:
            out.setdefault(group_of(x[0]), []).append(x)
    return out


def current(groups):
    """The group the newest round is in, or None."""
    return max(groups, key=lambda g: groups[g][-1][0]["ended_at"] or 0) if groups else None


def retros():
    return rounds.dicts(rounds.read_json(KEPT).get("retros"))


def report():
    every = load()
    groups, lead, out_of = grouped(every), leads(every), {}
    for rec, _, _ in every:
        if unfit(rec):
            out_of[unfit(rec)] = out_of.get(unfit(rec), 0) + 1
    now = current(groups)
    out = {"records": str(rounds.HISTORY), "rounds": len(every), "left_out": out_of, "jev": setting("BATCH_JEV") == "1", "figures": FIGURES, "may_propose": False, "why_not": "no round that can be compared yet", "current": None, "others": []}
    for g, some in groups.items():
        last = some[-1][0]
        told = {"group": g, "version": last["version"], "settings": last["settings"], **windows(some, lead), "all": figures(some, lead)}
        recs = [rec for rec, _, _ in some]
        told.update(spent=spent(recs), refuting=refuting(recs))
        if g != now:
            out["others"].append(told)
            continue
        out["current"] = {**told, "owner": owner(some), "each": [row(*x) for x in some]}
        out["may_propose"] = told["baseline"] is not None
        out["why_not"] = None if out["may_propose"] else f"{told['merged_so_far']} of the {BASELINE} merged rounds a baseline takes, on this version and these settings"
    out["past"] = [after(r, groups.get(now, []), lead) for r in retros()]
    return out


def after(r, some, lead):
    """A past retro, with each proposal's figure over the rounds of the current group that ended since: those from before
    it would hide what a change did."""
    since = [x for x in some if (x[0]["ended_at"] or 0) > (rounds.number(r.get("at")) or 0)]
    told = figures(since, lead)
    return {**r, "since": {"rounds": told["rounds"], "merged_rounds": told["merged_rounds"], "enough": told["merged_rounds"] >= BASELINE,
                           "same_version_and_settings": bool(some) and r.get("group") == group_of(some[-1][0])},
            "proposals": [{**p, "now": told["figures"].get(p.get("figure"))} for p in rounds.dicts(r.get("proposals"))]}


# --- the owner's word --------------------------------------------------------------------

class Refused(Exception):
    pass


def checked(p, held):
    """One proposal as it is kept, or Refused."""
    if not isinstance(p, dict):
        raise Refused("a proposal is an object")
    text = {k: p.get(k) for k in ("what", "change")}
    if any(not isinstance(v, str) or not v.strip() for v in text.values()):
        raise Refused("a proposal needs `what` and `change`, in words")
    if p.get("kind") not in KINDS:
        raise Refused(f"a proposal's kind is one of {', '.join(KINDS)}")
    if p.get("figure") not in FIGURES:
        raise Refused(f"a proposal's figure is one of {', '.join(FIGURES)}")
    if p.get("approved") not in (True, False):
        raise Refused("a proposal is `approved` true or false, the owner's word")
    if GUARDRAILS.search(f"{p['what']} {p['change']}"):
        raise Refused(f"{GUARDRAILS.pattern[4:-3].replace('|', ', ')} are the workflow's guardrails: no retro changes them")
    if p["kind"] != "settle" and SETS_TOPIC.search(f"{p['what']} {p['change']}"):
        raise Refused("a topic for BATCH_SETTLE_TOPICS is proposed as settle, with its topic; an empty value, which turns it off, as a setting")
    out = {**text, "kind": p["kind"], "figure": p["figure"], "approved": p["approved"], "before": held["all"]["figures"][p["figure"]]}
    if p["kind"] == "settle":
        if p.get("topic") not in MAY_SETTLE:
            raise Refused(f"only {' and '.join(MAY_SETTLE)} may be settled without the owner, never {p.get('topic')!r}")
        if not held["owner"]["settle"][p["topic"]]["enough"]:
            raise Refused(f"too few answers as recommended to settle {p['topic']} without the owner")
        out["topic"] = p["topic"]
    if isinstance(p.get("issue"), int) and not isinstance(p["issue"], bool):
        out["issue"] = p["issue"]
    return out


def done(proposals):
    """Ends a retro: the next reminder counts from here, and the next retro reads what became of its proposals."""
    if not isinstance(proposals, list):
        raise Refused("the proposals are a list, empty when there are none")
    if len(proposals) > MOST_PROPOSALS:
        raise Refused(f"at most {MOST_PROPOSALS} proposals")
    told = report()
    if proposals and not told["may_propose"]:
        raise Refused(f"nothing can be proposed yet: {told['why_not']}")
    kept = [checked(p, told["current"]) for p in proposals]
    if sum(p["kind"] == "settle" for p in kept) > 1:
        raise Refused("one topic at a time may be settled without the owner")
    new = {"at": round(time.time(), 1), "group": told["current"] and told["current"]["group"], "version": told["current"] and told["current"]["version"], "proposals": kept}
    KEPT.parent.mkdir(parents=True, exist_ok=True)
    rounds.write(KEPT, (json.dumps({"retros": [*retros(), new]}, indent=1) + "\n").encode())
    return new


def due():
    """How many rounds ended on this computer since the last retro, up to BASELINE. Newest first, so only those few
    records are read."""
    since, n = max([r["at"] for r in retros() if rounds.number(r.get("at")) is not None], default=0), 0
    for p in sorted(rounds.HISTORY.glob("*.json"), key=lambda p: [int(x) for x in re.findall(r"\d+", p.stem)], reverse=True):
        rec = rounds.read_json(p)
        ended = rounds.number(rec.get("ended_at"))
        if rec.get("imported") or ended is None:
            continue
        if ended <= since:
            break
        n += 1
        if n == BASELINE:
            break
    return n
