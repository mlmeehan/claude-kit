#!/usr/bin/env bash
# Tests batch-retro, the arithmetic of /batch:retro, on round records written here, so each figure is known beforehand.
# Words that must never be in the report start SECRET.
set -uo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
export BATCH_JOURNALS_DIR=$tmp/none BATCH_GH=$tmp/nogh
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/nogh" && chmod +x "$tmp/nogh"
state=$XDG_STATE_HOME/batch/testproj
checks=0 failures=0 rc=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, err '$(head -c 400 "$tmp/err")', out '$(jq -c '.current.baseline // .' "$tmp/out" 2>/dev/null | head -c 900)')"; fi; }
retro() { "$root/batch-retro" "$@" >"$tmp/out" 2>"$tmp/err"; rc=$?; }
q() { jq -e "$1" "$tmp/out" >/dev/null 2>&1; }
done_() { printf '%s' "$1" | "$root/batch-retro" --done >"$tmp/out" 2>"$tmp/err"; rc=$?; }
# rounds JSON...: writes one round each. A round starts at k hours and lasts 1000 s: triage to 100, a build to 400, the
# review to 500 (a refuter, then a fix), the gate to 700, CI to 900, the land to 1000. The owner merges 600 s after.
cat >"$tmp/rounds.py" <<'EOF'
import json, sys
from pathlib import Path
state = Path(sys.argv[1])
T = 2_000_000_000
def step(label, role, phase, a, b, t0, out, issues=()):
    return {"label": label, "role": role, "phase": phase, "agent": label, "issues": list(issues), "start": t0 + a, "end": t0 + b, "answered": True, "turns": 1, "effort": "",
            "helpers": 0, "tokens_by_model": {"m": {"input_tokens": 1, "output_tokens": out, "cache_creation_input_tokens": 10, "cache_read_input_tokens": 100}}}
for arg in sys.argv[2:]:
    o = {"k": 1, "pr": "owner", "version": "v1", "settings": {"max": 10}, "n": 2, "bucket": False, "questions": [], "by_setting": [], "more": {}, "build_s": 300, **json.loads(arg)}
    k, n = o["k"], o["n"]
    t0, end = T + k * 3600, T + k * 3600 + 700 + o["build_s"]
    b = o["build_s"] - 300
    batch = f"2033-05-{18 + k // 24:02d}-{k % 24 + 1}"
    issues = [100 * k + i for i in range(1, n + 1)]
    steps = [step("triage #1", "triage", "Triage", 0, 100, t0, 100, issues), step("build #1", "build", "Build", 100, 400 + b, t0, 500, issues)]
    if o["pr"] != "none":
        steps += [step("spec r1", "spec", "Review", 400 + b, 440 + b, t0, 50), step("refute r1", "refute", "Review", 440 + b, 460 + b, t0, 60), step("fix r1", "fix", "Fix", 460 + b, 490 + b, t0, 40),
                  step("spec r2", "spec", "Review", 490 + b, 500 + b, t0, 50), step("gate", "gate", "Gate", 500 + b, 700 + b, t0, 10), step("ci", "ci", "Ship", 700 + b, 900 + b, t0, 10),
                  step("land", "land", "Ship", 900 + b, 1000 + b, t0, 10)]
    phase, role = {}, {}
    for s in steps:
        for into, key in ((phase, s["phase"]), (role, s["role"])):
            into[key] = into.get(key, 0) + s["end"] - s["start"]
    fates = [] if o["pr"] == "none" else ["refuted", "fixed", "fixed", "disputed"]
    rec = {"schema": 1, "batch": batch, "project": "testproj", "version": {"plugin": f"p{k}", "workflow": o["version"], "script": "s"}, "settings": o["settings"],
           "runs": [f"wf_{k}"], "legs": 1, "untimed_steps": 0, "unread_steps": 0, "outcome": {"workflow": "merged", "none": "nothing"}.get(o["pr"], "escalated"),
           "pr": None if o["pr"] == "none" else k, "reasons": ["SECRET reason"], "started_at": t0, "ended_at": end, "seconds": end - t0, "between_runs_s": 0,
           "waited_on": {"phase": phase, "role": role, "idle_s": end - t0 - sum(phase.values()), "path": None}, "build_parallelism": {"average": 1.5, "most": 2},
           "issues": [{"issue": i, "outcome": "merged" if o["pr"] != "none" else "left", "triaged_at": t0, "merged_at": t0 + 400, "wait_shared_files_s": 7} for i in issues],
           "left": [{"number": 9, "kind": "owner-answer", "why": "SECRET why"}], "passes": [] if o["pr"] == "none" else [{"pass": 1}, {"pass": 2}],
           "findings": [{"id": str(i), "lenses": ["spec"], "fate": f, "doubted": f in ("refuted", "disputed"), "finding": "SECRET finding", "file": "SECRET/file"} for i, f in enumerate(fates)],
           "findings_agree": True, "failures": {"gate SECRET/test": 2}, "steps": steps, **o["more"]}
    escs = [{"uid": f"{i}.1", "issue": issues[0], "id": f"D{i}", "batch": batch, "kind": "question", "topics": ["product_direction"], "asked_at": t0, "ended_at": t0 + 60, "outcome": "answered", "choice": "recommended",
             "noted": False, "changed": False, "joined": False, "question": "SECRET question", "answer": "SECRET answer", **x} for i, x in enumerate(o["questions"])]
    if o["pr"] in ("owner", "open", "closed"):
        escs.append({"uid": f"pr{k}", "kind": "pr", "topics": ["owner-paths"], "asked_at": end, "ended_at": None if o["pr"] == "open" else end + 600, "outcome": {"owner": "merged"}.get(o["pr"], o["pr"]), "choice": None})
    d = state / "history"
    paths = (d / "bucket" / batch / f"wf_{k}" / "round.json", d / "bucket" / batch / f"wf_{k}" / "escalations.json") if o["bucket"] else (d / f"{batch}.json", d / "escalations" / f"{batch}.json")
    for p, v in zip(paths, (rec, {"schema": 1, "batch": batch, "imported": False, "decisions": [{"issue": issues[0], "id": "S", "topics": [], "outcome": "settled", "answer": "SECRET"}, *({"issue": issues[0], "id": f"S{i}", "topics": ["product_direction"], "outcome": "settled", "answer": "SECRET", "setting": "BATCH_SETTLE_TOPICS=product_direction", **x} for i, x in enumerate(o["by_setting"]))], "escalations": escs})):
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(v))
EOF
rounds() { python3 "$tmp/rounds.py" "$state" "$@"; }
afresh() { rm -rf "$state"; mkdir -p "$state"; }
proposal() { jq -nc --arg kind "$1" --arg topic "${2:-}" '{what: "a thing", change: "this line", kind: $kind, figure: "merge_owner_s", approved: true} + (if $topic == "" then {} else {topic: $topic} end)'; }

# escaped K FINAL DEFECTS: what came back of round K, its 14 days over or not.
escaped() { python3 - "$state" "$@" <<'EOF2'
import json, sys
from pathlib import Path
p = next(p for p in Path(sys.argv[1], "history/escalations").glob(f"*-{int(sys.argv[2]) + 1}.json"))
f = json.loads(p.read_text())
f["defects"] = {"merged_at": 0, "until": 10, "tried_at": 5, "read_at": 10 if sys.argv[3] == "final" else 5, "found": json.loads(sys.argv[4])}
p.write_text(json.dumps(f))
EOF2
}

# Nothing yet, then too little.
afresh
retro --offline
check "no record: says so" q '.may_propose == false and .current == null and .why_not != null and .rounds == 0' && check "  exit 0" test "$rc" = 0
retro --due
check "  and none is due" test "$(cat "$tmp/out")" = 0
rounds '{"k": 1}' '{"k": 2, "pr": "workflow"}' '{"k": 3}' '{"k": 4}' '{"k": 5, "pr": "open"}' '{"k": 6, "pr": "closed"}' '{"k": 7, "pr": "none"}'
retro --offline
check "four merged: no baseline" q '.may_propose == false and .current.baseline == null and .current.merged_so_far == 4 and (.why_not | startswith("4 of the 5"))'
check "  a PR still open, or closed, is no merge" q '[.current.each[].pr] == ["merged", "merged", "merged", "merged", "waiting", "closed", "none"]'
check "  the figures are there all the same" q '.current.all.rounds == 7 and .current.all.merged_rounds == 4 and .current.all.waiting_rounds == 1'
check "  escaped defects not read: said so, never none" q '.current.all | .escaped_defects.unread_rounds == 4 and .figures.escaped_per_issue == null'
escaped 1 final '[{"kind": "reopened", "issue": 101, "pr": null, "by": null, "at": 1}, {"kind": "named", "issue": null, "pr": 1, "by": 900, "at": 2}]'
escaped 2 final '[]'
escaped 3 watched '[{"kind": "reverted", "issue": null, "pr": 3, "by": 901, "at": 1}]'
retro --offline
check "  read: each kind, and how many rounds may still get one" q '.current.all.escaped_defects == {"reopened": 1, "reverted": 1, "named": 1, "unfixed": 0, "final_rounds": 2, "still_watched_rounds": 1, "unread_rounds": 1}'
check "  the figure is of the rounds whose 14 days are over alone" q '.current.all.figures.escaped_per_issue == 0.5'
check "  and which they are" q '.current.each[0].escaped == [{"kind": "reopened", "issue": 101, "pr": null, "by": null}, {"kind": "named", "issue": null, "pr": 1, "by": 900}] and .current.each[3].escaped == null'
done_ "[$(proposal setting)]"
check "  a proposal is refused" test "$rc" = 1 && check "  saying why" grep -q "4 of the 5 merged rounds" "$tmp/err" && check "  and nothing kept" test ! -e "$state/retros.json"

# The fifth: each figure, worked out by hand. Seven rounds with a PR (one still open, one closed), one without.
rounds '{"k": 8, "n": 4}'
retro --offline
check "the fifth: a baseline" q '.may_propose and .why_not == null and .current.baseline.rounds == 8 and .current.baseline.merged_rounds == 5 and .current.later == null'
check "  issues merged: those of rounds whose PR merged" q '.current.baseline.issues_merged == 12 and .current.baseline.figures.issues_per_round == 2.4'
check "  round time, passes, builds" q '.current.baseline.figures | .round_s == 1000 and .passes_per_round == 2 and .parallel_builds == 1.5'
check "  merge time, the workflow's and the owner's apart" q '.current.baseline.figures | .merge_s == 1100 and .merge_machine_s == 500 and .merge_owner_s == 600'
check "  split by what it went to" q '.current.each[0].merge_split == {"gate_s": 200, "ci_s": 200, "landing_s": 100, "other_s": 0, "owner_s": 600} and .current.each[1].merge_split.owner_s == 0'
# 6 rounds of 830 output tokens, and the one with no PR 600: shared by the 12 issues that merged.
check "  tokens for each merged issue: every round's but the one still waiting" q '.current.baseline.figures.output_tokens_per_issue == ((6 * 830 + 600) / 12 | round)'
check "  escalations for each issue: a PR left to the owner is one" q '.current.baseline.figures | .escalations_per_issue == 0.33 and .owner_held_share == 0.86'
check "  lead time: first triage to merge" q '.current.baseline.figures.lead_s == 1600'
check "refuting: what it removed, its cost, what got by it" q '.current.refuting | .findings == 28 and .fates.refuted == 7 and .fates.disputed == 7 and .refuting.waited_s == 140 and .refuting.each.output_tokens == 60 and .refuting.each.waited_s == 20 and .fixing.each.output_tokens == 20'
check "  what the first refuter doubted, by what became of it: a dispute that held is no find saved" q '.current.refuting.doubted == {"all": 14, "refuted": 7, "jev-dropped": 0, "fixed": 0, "disputed": 7, "open": 0}'
check "time by phase adds up" q '.current.spent | ([.waited_s[]] | add) + .idle_s == .rounds_s'
check "build waits, issues left out, failures by kind" q '.current.spent | .build_waits_s.wait_shared_files_s == 126 and .left_out == {"owner-answer": 8} and .failures == {"gate": 16}'
check "what held the PRs" q '.current.owner.topics["owner-paths"] | .asked == 6 and .merged == 4 and .wait_s == 600'
check "no wording in the report" test "$(grep -c SECRET "$tmp/out")" = 0

# Later rounds, beside the baseline; few of them say little. Another version or other settings are another group.
rounds '{"k": 9, "build_s": 1300}'
retro --offline
check "a later round is beside the baseline, not in it" q '.current.baseline.figures.round_s == 1000 and .current.later.figures.round_s == 2000 and .current.change_pct.round_s == 100 and .current.later_enough == false'
rounds '{"k": 10}' '{"k": 11}' '{"k": 12}' '{"k": 13}'
retro --offline
check "  five of them are enough" q '.current.later_enough'
rounds '{"k": 30, "settings": {"max": 4}}'
retro --offline
check "other settings: a group of its own, with no baseline yet" q '.may_propose == false and .current.merged_so_far == 1 and .current.settings.max == 4 and (.others | length) == 1 and .others[0].baseline.figures.round_s == 1000'
rounds '{"k": 31, "version": "v2"}'
retro --offline
check "another version: the same" q '(.others | length) == 2 and .current.version.workflow == "v2"'
check "  a plugin commit that changed no part of the workflow is the same version" q '[.others[].all.rounds] | sort == [1, 13]'
check "  what each earlier group spent by role and model, and its refuting, are kept" q '[.others[] | select(.all.rounds == 13)][0] | .spent.by_role.build.output_tokens == 6500 and .spent.by_model.m.output_tokens > 0 and .refuting.doubted.all == 24'

# Beside the figures: the models each window ran on, what rose from nothing, and the helpers the steps started.
afresh
rounds '{"k": 1}' '{"k": 2}' '{"k": 3}' '{"k": 4}' '{"k": 5}' '{"k": 6}'
for k in 1 2 3 4 5; do escaped "$k" final '[]'; done
escaped 6 final '[{"kind": "reopened", "issue": 601, "pr": null, "by": null, "at": 1}]'
python3 - "$state/history" <<'EOF3'
import json, sys
from pathlib import Path
for p in Path(sys.argv[1]).glob("*.json"):
    r = json.loads(p.read_text())
    for s in r["steps"]:
        if s["role"] == "build":
            s["helpers"] = 2
        if r["pr"] == 6 and s["role"] == "spec":
            s["tokens_by_model"] = {"m2": s["tokens_by_model"]["m"]}
    if r["pr"] == 6:
        r["steps"] = [s for s in r["steps"] if s["role"] != "fix"]
    p.write_text(json.dumps(r))
EOF3
retro --offline
check "the models each role ran on, beside both windows" q '.current | .baseline.models.spec == ["m"] and .later.models.spec == ["m2"] and .later.models.build == ["m"] and (.baseline.models | has("gate") | not)'
check "  and the roles whose models differ, not one that only didn't run" q '.current.models_differ == ["spec"]'
check "a figure that rose from zero is listed: it has no percentage" q '.current | .rose_from_zero == {"escaped_per_issue": 0.5} and (.change_pct | has("escaped_per_issue") | not)'
check "helpers are counted by the role that started them" q '.current.spent.by_role | .build.helpers == 12 and .spec.helpers == 0'

# What can't be compared is left out, and counted.
afresh
rounds '{"k": 1, "more": {"imported": true}}' '{"k": 2, "more": {"untimed_steps": 1}}' '{"k": 3, "more": {"unread_steps": 2}}' '{"k": 4, "more": {"findings_agree": false}}' '{"k": 5, "more": {"schema": 99}}' '{"k": 6}' '{"k": 7, "more": {"legs": 2}}'
retro --offline
check "imported, short and miscounted rounds are left out, with why" q '.left_out == {"imported": 1, "incomplete": 2, "findings-miscounted": 1} and .current.all.rounds == 2 and .rounds == 6'
check "  a resumed round has no merge time" q '.current.each[1] | .merge_s == null and .round_s == 1000'
echo 'not json' >"$state/history/2033-06-01-1.json"
retro --offline
check "  a record that can't be read is passed over" q '.rounds == 6'
retro --due
check "an imported round makes no retro due, one that can't be read is passed over" test "$(cat "$tmp/out")" = 5
rm "$state/history/escalations"/*
retro --offline
check "what a round put to the owner unknown: never none" q '.current.owner.unknown_rounds == 2 and .current.all.figures.escalations_per_issue == null'

# Other computers' rounds, from the bucket.
afresh
rounds '{"k": 1}' '{"k": 2}' '{"k": 3}' '{"k": 4, "bucket": true}' '{"k": 5, "bucket": true}' '{"k": 1, "bucket": true}'
retro --offline
check "the bucket's rounds count, each once" q '.may_propose and .rounds == 5 and ([.current.each[].here] == [true, true, true, false, false])'
retro --due
check "  but make no retro due here" test "$(cat "$tmp/out")" = 3

# Which topics may be settled without the owner.
afresh
ten=$(jq -nc '[range(10) | {}]')
rounds "{\"k\": 1, \"questions\": $ten}" '{"k": 2, "questions": [{"topics": ["product_direction", "policy"], "choice": "option"}, {"topics": ["policy"]}, {"topics": ["adr_change"]}]}' '{"k": 3}' '{"k": 4}' '{"k": 5}'
retro --offline
check "ten answered as recommended, for that topic alone: enough" q '.current.owner.settle.product_direction == {"answered": 10, "as_recommended": 10, "share": 1, "enough": true}'
check "  one isn't" q '.current.owner.settle.adr_change.enough == false' && check "  and a policy is never a choice" q '.current.owner.settle | keys == ["adr_change", "product_direction"]'
for t in policy data_migration spending_or_terms owner-paths; do
    done_ "[$(proposal settle "$t")]"
    check "settling $t is refused" test "$rc" = 1
done
done_ "[$(proposal settle adr_change)]"
check "settling on too few answers is refused" test "$rc" = 1
done_ "[$(proposal settle product_direction), $(proposal settle product_direction)]"
check "two at a time are refused" test "$rc" = 1 && check "  nothing of these kept" test ! -e "$state/retros.json"
rounds '{"k": 6, "questions": [{"noted": true}, {"changed": true}]}'
retro --offline
check "a note, or a change of mind, isn't the recommendation as it stood" q '.current.owner.settle.product_direction | .answered == 12 and .as_recommended == 10 and .enough == false'

# What BATCH_SETTLE_TOPICS settled, beside what the Decider settled without it.
afresh
differs='{"differs": {"at": 1, "note": "SECRET note"}}'
rounds '{"k": 1}' '{"k": 2}' '{"k": 3}' '{"k": 4}' '{"k": 5}'
retro --offline
check "nothing settled by the setting: none, and no share" q '.current.owner.settled_by == {"decider": {"settled": 5, "differs": 0, "share": 0}, "setting": {"settled": 0, "differs": 0, "share": null}}'
on='"settings": {"max": 10, "BATCH_SETTLE_TOPICS": "product_direction"}'
rounds "{\"k\": 6, $on, \"by_setting\": [{}, $differs]}" "{\"k\": 7, $on, \"by_setting\": [{}, {}]}"
retro --offline
check "with it set, rounds are a group of their own" q '.current.settings.BATCH_SETTLE_TOPICS == "product_direction" and .current.all.rounds == 2 and .others[0].all.rounds == 5'
check "  how many it settled, and how many of those the owner would have chosen otherwise" q '.current.owner.settled_by == {"decider": {"settled": 2, "differs": 0, "share": 0}, "setting": {"settled": 4, "differs": 1, "share": 0.25}}'
check "  the whole beside the rounds before it" q '.current.all.figures.differs_share == 0.167 and .others[0].all.figures.differs_share == 0'
# The setting takes the evidence a topic does: as a plain setting it would go past it. Turning it off needs none.
afresh
rounds '{"k": 1}' '{"k": 2}' '{"k": 3}' '{"k": 4}' '{"k": 5}'
for x in '.change = "BATCH_SETTLE_TOPICS=product_direction"' '.what = "set BATCH_SETTLE_TOPICS = product_direction"' '.kind = "run" | .change = "BATCH_SETTLE_TOPICS=\"product_direction\""'; do
    done_ "[$(proposal setting | jq -c "$x")]"
    check "BATCH_SETTLE_TOPICS is proposed as settle, with its evidence, never otherwise" test "$rc" = 1 && check "  saying so" grep -q 'proposed as settle' "$tmp/err"
done
done_ "[$(proposal setting | jq -c '.what = "ask the owner again" | .change = "BATCH_SETTLE_TOPICS="')]"
check "  emptying it is a setting like any other" test "$rc" = 0

# Ending a retro.
afresh
rounds "{\"k\": 1, \"questions\": $ten}" '{"k": 2}' '{"k": 3}' '{"k": 4}' '{"k": 5}' '{"k": 6}'
p=$(proposal setting)
for bad in '{}' 'nonsense' '[1]' "[$p, $p, $p, $p]" "[$(jq -c '.figure = "speed"' <<<"$p")]" "[$(jq -c '.kind = "other"' <<<"$p")]" "[$(jq -c 'del(.approved)' <<<"$p")]" "[$(jq -c '.change = " "' <<<"$p")]" "[$(jq -c '.change = "BATCH_OWNER_PATHS=x"' <<<"$p")]" "[$(jq -c '.what = "drop BATCH_GATE"' <<<"$p")]"; do
    done_ "$bad"
    check "refused: ${bad:0:40}" test "$rc" = 1 && check "  in a line" test "$(wc -l <"$tmp/err" | tr -d ' ')" = 1 && check "  nothing kept" test ! -e "$state/retros.json"
done
retro --due
check "a retro is due after five rounds" test "$(cat "$tmp/out")" = 5
# These rounds are in the future, so a retro ended now is before them: the records are put in the past for this.
python3 - "$state" <<'EOF'
import json, sys
from pathlib import Path
for p in Path(sys.argv[1]).glob("history/*.json"):
    r = json.loads(p.read_text()); r["ended_at"] -= 10**9; p.write_text(json.dumps(r))
EOF
done_ "[$(jq -c '.change = "BATCH_GATE_WAIT_S=500"' <<<"$p"), $(jq -c '.approved = false | .issue = 7 | .kind = "plugin"' <<<"$p")]"
check "done: kept, with the figure as it was" q '.proposals | length == 2 and .[0].before != null and .[1].approved == false and .[1].issue == 7' && check "  readable by its owner alone" test "$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$state/retros.json")" = 0o600
retro --due
check "  and none is due" test "$(cat "$tmp/out")" = 0
retro --offline
check "the next retro reads them; with no round since, no figure now" q '.past | length == 1 and .[0].since.rounds == 0 and (.[0].proposals[0] | .before != null and .now == null and .what == "a thing")'
rounds '{"k": 20, "pr": "workflow"}' '{"k": 21, "pr": "workflow"}'
retro --offline
check "  then only by the rounds since" q '.past[0] | .since == {"rounds": 2, "merged_rounds": 2, "enough": false, "same_version_and_settings": true} and .proposals[0].now == 0'
done_ '[]'
check "a retro with no proposal is kept too" test "$(jq '.retros | length' "$state/retros.json")" = 2

# batch-next says when one is due, on stderr, and only then.
next() { (cd "$BATCH_ROOT" && "$root/batch-next" --args '{}') >"$tmp/out" 2>"$tmp/err"; rc=$?; }
next
check "batch-next: not due, no word" test "$(grep -c retro "$tmp/err")" = 0
rm "$state/history"/*.json
rounds '{"k": 1}' '{"k": 2}' '{"k": 3}' '{"k": 4}'
next
check "  nor after four" test "$(grep -c retro "$tmp/err")" = 0
rounds '{"k": 5}'
next
check "  five: one line" test "$(grep -c '/batch:retro is due' "$tmp/err")" = 1 && check "  and not on stdout" test "$(grep -c retro "$tmp/out")" = 0

# It brings the records up to date first; what fails is a note, and the records here are read.
BATCH_S3_URL=http://127.0.0.1:9 BATCH_S3_BUCKET=records BATCH_S3_KEY_CMD='echo a; echo b' retro
check "the bucket out of reach: a note" q '.notes | any(startswith("batch-bucket: "))' && check "  and the report all the same" q '.rounds == 5' && check "  exit 0" test "$rc" = 0

# The workflow's version: a digest that only what shapes a round changes.
cp -R "$plugin" "$tmp/plug"
v() { PYTHONPATH=$tmp/plug/lib python3 -c 'import rounds; print(rounds.workflow_version())'; }
was=$(v)
echo >>"$tmp/plug/README.md"; echo >>"$tmp/plug/lib/retro.py"; echo >>"$tmp/plug/bin/batch-tally"; echo >>"$tmp/plug/skills/retro/SKILL.md"
python3 - "$tmp/plug/reference/batch-workflow.md" <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
for x in ("Telemetry", "Command", "Report"):  # sections no agent reads
    n = s.replace(f"\n## {x}\n", f"\n## {x}\n\nMore.\n", 1); assert n != s; s = n
open(p, "w").write(s)
EOF
check "what only measures leaves the version as it was" test "${#was}" = 12 -a "$(v)" = "$was"
for f in workflows/batch.js agents/batch-builder.md hooks/batch-guard.sh bin/batch-land lib/jev.json reference/batch-workflow.md; do
    cp "$tmp/plug/$f" "$tmp/kept"
    if [[ $f == reference/* ]]; then python3 -c 'import sys; p = sys.argv[1]; s = open(p).read(); open(p, "w").write(s.replace("## Refute\n", "## Refute\n\nMore.\n", 1))' "$tmp/plug/$f"; else echo >>"$tmp/plug/$f"; fi
    check "  $f changes it" test "$(v)" != "$was"
    cp "$tmp/kept" "$tmp/plug/$f"
done
check "  and back" test "$(v)" = "$was"

# The skill names only what there is.
skill=$plugin/skills/retro/SKILL.md
check "only the owner starts the retro" grep -qx 'disable-model-invocation: true' "$skill"
check "its example is a proposal batch-retro takes" test "$(sed -n 's/^ *\[{"what".*"figure": "\([a-z_]*\)".*/\1/p' "$skill")" = merge_owner_s

echo "test retro: $checks checks, $failures failures"
((failures == 0))
