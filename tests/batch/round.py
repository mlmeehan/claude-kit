"""One whole round on disk, as Claude Code leaves it, for tally.sh: round.py SESSION RUN_DIR BATCH CHECKOUT writes the
journal, every agent's transcript, a helper agent's, and the run file. Words that must never leave the state folder
start SECRET. With a fifth argument, the round was stopped 50 s into its gate and resumed at 4,950 s."""
import json
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

session, run, batch, checkout = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
T0 = datetime(2031, 2, 3, 14, tzinfo=timezone.utc)


def out(v):
    return {"exit": 0, "out": v if isinstance(v, str) else json.dumps(v)}


def finding(file, text):
    return {"file": file, "line": 1, "finding": text, "why": "SECRET why", "issue": 1}


# label, phase, start and end in seconds, answer. Builds: #1 and #2 side by side, #3 after #1, whose file it shares.
STEPS = [
    ("batch id", "Select", 0, 1, out(batch)),
    ("scope", "Select", 1, 2, out({"order": [{"number": n, "blocked_by": []} for n in (1, 2, 3, 4)]})),
    ("triage #1", "Triage", 2, 30, {"number": 1}),
    ("triage #2", "Triage", 2, 40, {"number": 2}),
    ("triage #3", "Triage", 2, 20, {"number": 3}),
    ("triage #4", "Triage", 2, 25, {"number": 4}),
    ("integration branch", "Build", 40, 50, out({"branch": "b"})),
    ("capacity #1", "Build", 50, 55, out({"ok": True})),
    ("capacity #2", "Build", 50, 55, out({"ok": True})),
    ("build #1", "Build", 55, 346, {"number": 1, "status": "done"}),
    ("build #2", "Build", 55, 255, {"number": 2, "status": "done"}),
    ("merge #2", "Build", 255, 256, out({"merged": True})),
    ("merge #1", "Build", 346, 351, out({"merged": True})),
    ("capacity #3", "Build", 352, 357, out({"ok": True})),
    ("build #3", "Build", 357, 866, {"number": 3, "status": "done"}),
    ("merge #3", "Build", 866, 868, out({"merged": True})),
    ("spec r1", "Review", 868, 900, {"findings": [finding("a", "SECRET one"), finding("b", "SECRET two")]}),
    ("standards r1", "Review", 868, 910, {"findings": [finding("a", "secret ONE "), finding("c", "SECRET three"), finding("d", "SECRET four")]}),
    ("refute r1", "Review", 910, 930, {"verdicts": [{"id": "0 r1", "refuted": False}, {"id": "1 r1", "refuted": True}]}),
    ("refute2 r1", "Review", 930, 940, {"verdicts": [{"id": "1 r1", "refuted": True}]}),
    ("jev 2 r1", "Review", 940, 945, out({"route": {"keep": "no", "kind": "nit"}})),
    ("fix r1", "Review", 945, 1000, {"fixed": ["0 r1"], "not_fixed": [{"id": "3 r1", "why": "SECRET no"}], "head": "x"}),
    ("refute dispute r1", "Review", 1000, 1010, {"verdicts": [{"id": "3 r1", "refuted": True}]}),
    ("spec r2", "Review", 1010, 1030, {"findings": [finding("e", "SECRET five")]}),
    ("standards r2", "Review", 1010, 1020, {"findings": []}),
    ("gate", "Gate", 1030, 1330, {"passed": True}),
    ("ci", "Ship", 1330, 1400, None),
]


def at(s):
    return (T0 + timedelta(seconds=s)).isoformat().replace("+00:00", "Z")


def message(i, s, model, output):
    return {"type": "assistant", "timestamp": at(s), "cwd": checkout,
            "message": {"id": i, "model": model, "usage": {"input_tokens": 1, "output_tokens": output, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}}}


def lines(path, xs):
    path.write_text("".join(json.dumps(x) + "\n" for x in xs))


# A resume replays what had answered (cached, at the resume's time, with no duration) and starts the rest again under the
# same key, as another agent.
resumed = 4950 if len(sys.argv) > 5 else 0
journal, progress = [{"type": "launched"}], []
if resumed:
    gate = next(n for n, x in enumerate(STEPS) if x[0] == "gate")
    journal.append({"type": "started", "key": f"k{gate}", "agentId": "stopped", "label": "gate", "phase": "Gate"})
    lines(run / "agent-stopped.jsonl", [message(f"stopped-{s}", s, "claude-opus", 1) for s in (1030, 1080)])
for n, (label, phase, start, end, answer) in enumerate(STEPS):
    agent = "a1" if label == "build #1" else f"s{n}"
    cached = resumed and start < 1030
    if resumed and not cached:
        start, end = start - 1030 + resumed, end - 1030 + resumed
    journal.append({"type": "started", "key": f"k{n}", "agentId": agent, "label": label, "phase": phase})
    if answer is not None:
        journal.append({"type": "result", "key": f"k{n}", "agentId": agent, "result": answer})
    lines(run / f"agent-{agent}.jsonl", [message(f"{agent}-{s}", s, "claude-opus", 1) for s in (start, end)])
    progress.append({"type": "workflow_agent", "agentId": agent, "label": label, "startedAt": (T0.timestamp() + (resumed if cached else start)) * 1000,
                     **({"cached": True} if cached else {"durationMs": (end - start) * 1000})})
lines(run / "journal.jsonl", journal)
lines(session / "subagents" / "agent-h1.jsonl", [message("h1", 60, "claude-haiku", 9)])
(session / "subagents" / "agent-h1.meta.json").write_text(json.dumps({"parentAgentId": "a1"}))
(session / "workflows" / f"{run.name}.json").write_text(json.dumps({
    "startTime": (T0.timestamp() + resumed) * 1000, "durationMs": (370 if resumed else 1400) * 1000, "script": "export const meta = {}", "logs": [], "workflowProgress": progress,
    "result": {"batch": batch, "outcome": "escalated", "dropped": [{"number": 4, "kind": "owner-answer", "why": "SECRET answer"}],
               "review": {"rounds": 2, "found": 5, "confirmed": 3},
               "measured": {"max": 10, "parallel": 2, "land": True, "failures": {"review SECRET/file.py": 2},
                            "built": [{"number": 1, "blocked_by": [], "after": []}, {"number": 2, "blocked_by": [], "after": []},
                                      {"number": 3, "blocked_by": [], "after": [1]}]}},
}))
