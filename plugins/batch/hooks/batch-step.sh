#!/usr/bin/env bash
# The batch workflow's board feed (the runbook, Board): the plugin's hooks.json runs it on every tool call (tick) and
# when a batch agent stops (SubagentStop: stop); it acts only inside the batch plugin's agents, and sends one `batch_step` record
# (the runbook, Telemetry), tagged with the project, at a step's first tool call, then at most once
# per BATCH_TICK_S (30) seconds, and once more when it stops. The record places the step's card: the
# [batch-step ...] tag the workflow puts on the prompt's first line names its batch, phase, label, issue, model and
# effort, and the agent's transcript gives its turns (API messages, each once) and tokens. Only Stop's input names the
# agent's own transcript (agent_transcript_path); a tool call's names the session's, so a tick finds the agent's beside
# it, as <session>/subagents/**/agent-<agent_id>.jsonl. The workflow harness wraps a computed prompt in a header and
# indents it, so the tag is read from any line of the agent's first prompts, not only the first.
#
#   batch-step.sh tick|stop < hook input JSON
#
# A due tick also sends the board's `batch_capacity` record, at most one per BATCH_TICK_S across every agent: what
# batch-capacity says with the running builds reserved, as the workflow asks it, and how many builds that lets
# run at once. A build's marker is filled by its ticks and emptied when it stops; one not ticked for
# BATCH_BUILD_MIN (15) minutes, longer than one tool call runs, is taken for dead.
#
# A tick that isn't due returns at once; a due one sends in the background, so no tool call waits on the collector.
# A step with no tag (not a workflow step) sends nothing. Never blocks: it exits 0 whatever happens.
set -uo pipefail
mode=${1:-tick}
input=$(cat)
# Only the batch plugin's own agents: the plugin runs this on every tool call of every session.
[[ $(jq -r '.agent_type // empty' <<<"$input" 2>/dev/null) =~ ^batch:batch-(reader|builder|gater|runner|command)$ ]] || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
[[ -n $cwd ]] && { cd "$cwd" 2>/dev/null || exit 0; }
plugin=$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/.." && pwd)
# shellcheck source=../lib/common.sh
. "$plugin/lib/common.sh" 2>/dev/null || exit 0
state=${BATCH_STEPS_DIR:-$BATCH_STATE/steps}
id=$(jq -r '.agent_id // empty' <<<"$input" 2>/dev/null) || exit 0
[[ $id =~ ^[A-Za-z0-9_-]+$ ]] || exit 0
mkdir -p "$state" 2>/dev/null || exit 0
now=$(date +%s)
f=$state/$id
builds=$state/../builds
if [[ $mode == tick && -f $f ]]; then
    read -r started last <"$f" || exit 0
    ((now - last >= ${BATCH_TICK_S:-30})) || exit 0
else
    started=$now
    [[ -f $f ]] && read -r started _ <"$f"
fi
echo "$started $now" >"$f"

send() {
    local attrs
    attrs=$(python3 -I - "$input" "$mode" "$started" "$now" <<'PY' 2>/dev/null
import glob, json, os, re, sys
h, mode, started, now = json.loads(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
path = h.get("agent_transcript_path") or ""
if not path:
    session = (h.get("transcript_path") or "").removesuffix(".jsonl")
    found = glob.glob(os.path.join(glob.escape(session), "subagents", "**", f"agent-{h.get('agent_id', '')}.jsonl"), recursive=True)
    path = found[0] if session and found else ""
tag, seen, model = None, set(), ""
tok = dict.fromkeys(("input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"), 0)
try:
    for line in open(path, errors="replace"):
        r = json.loads(line)
        m = r.get("message") or {}
        if not tag and r.get("type") == "user":
            c = m.get("content")
            text = c if isinstance(c, str) else " ".join(x.get("text", "") for x in c or [] if isinstance(x, dict))
            t = re.search(r"^\s*\[batch-step ([^\]]*)\]", text, re.M)
            if t:
                tag = dict(kv.split("=", 1) for kv in t.group(1).split() if "=" in kv)
        if r.get("type") == "assistant" and m.get("id") and m["id"] not in seen:
            seen.add(m["id"])
            model = m.get("model", model)
            for k in tok:
                tok[k] += (m.get("usage") or {}).get(k, 0) or 0
except Exception:
    pass
if not tag:
    sys.exit(1)
issue = int(tag.get("issue", "0") or 0)
label, phase = tag.get("label", ""), tag.get("phase", "")
column = "Merge" if label.startswith("merge") else phase
card = f"#{issue}" if issue else label.split("_")[0]
status = "done" if mode == "stop" else "running"
turns, elapsed = len(seen), max(0, now - started)
work = tok["input_tokens"] + tok["output_tokens"] + tok["cache_creation_input_tokens"]
size = f"{work / 1e6:.1f}M" if work >= 1e6 else f"{work // 1000}k"
mins = f"{elapsed // 3600}h{elapsed % 3600 // 60:02d}" if elapsed >= 3600 else f"{elapsed // 60}m"
short = {"medium": "med"}.get(tag.get("effort", ""), tag.get("effort", ""))
line = f"{'●' if status == 'running' else '✓'} {tag.get('model', '')}·{short} · t{turns} · {size} · {mins}"
print(json.dumps(dict(tok, batch=tag.get("batch", ""), phase=phase, label=label, issue=issue, column=column, card=card,
    status=status, model=tag.get("model", ""), effort=tag.get("effort", ""), model_id=model, turns=turns,
    work_tokens=work, elapsed_s=elapsed, started_at=started, line=line, parallel=int(tag.get("parallel", "0") or 0),
    agent_id=h.get("agent_id", ""), agent_type=h.get("agent_type", ""))))
PY
) || return 0
    [[ -n $attrs ]] || return 0
    if [[ $mode == tick && $(jq -r .label <<<"$attrs") == build_* ]]; then
        mkdir -p "$builds" && echo running >"$builds/$id"
        [[ -e $f ]] || : >"$builds/$id" # it stopped while this tick read its transcript
    fi
    # The panel's copy (batch-panel); a tick that finishes after the stop must not bring the step back.
    if mkdir -p "$state/../live" 2>/dev/null && [[ $mode == stop || -e $f ]]; then
        printf '%s\n' "$attrs" >"$state/../live/.$id.$mode" && mv "$state/../live/.$id.$mode" "$state/../live/$id.json"
    fi
    "$plugin/bin/batch-record" batch_step "$attrs" >/dev/null 2>&1
    [[ $mode == stop ]] || capacity "$attrs"
    return 0
}

# capacity ATTRS: the room for builds, for the batch and `parallel` ATTRS names (none in its tag: nothing to say).
capacity() {
    local batch parallel running line last=0 attrs
    read -r batch parallel < <(jq -r '"\(.batch) \(.parallel)"' <<<"$1")
    ((parallel > 0)) || return 0
    # One reader at a time across every agent: mkdir is atomic, and macOS has no flock. A lock older than a minute
    # is a dead hook's.
    local lock=$state/../capacity.lock
    if ! mkdir "$lock" 2>/dev/null; then
        [[ -n $(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null) ]] || return 0
        rmdir "$lock" 2>/dev/null; mkdir "$lock" 2>/dev/null || return 0
    fi
    read -r last <"$state/../capacity" 2>/dev/null
    if ((now - ${last:-0} < ${BATCH_TICK_S:-30})); then rmdir "$lock"; return 0; fi
    echo "$now" >"$state/../capacity"
    rmdir "$lock"
    running=$(find "$builds" -type f -size +0 -mmin "-${BATCH_BUILD_MIN:-15}" 2>/dev/null | wc -l)
    running=$((running))
    line=$("$plugin/bin/batch-capacity" --reserve "$running" 2>/dev/null) # exits 1 when there's no room
    attrs=$(jq -ce --arg batch "$batch" --argjson parallel "$parallel" --argjson running "$running" '
        ([$parallel - $running, 0] | max) as $left
        | (if .ok then $running + ([$left, .worktrees_fit] | min) else $running end) as $limit
        | . + {batch: $batch, parallel: $parallel, running: $running, limit: $limit,
            next: (if .ok and $left > 0 then "yes" else "no" end),
            held_by: (if .ok | not then .short | gsub(" "; ", ") elif $left > .worktrees_fit then "disk" else "parallel (\($parallel))" end),
            disk_line: "\(.worktrees_fit) more fit (\(.free_gb) GB free, keeps \(.min_free_gb))",
            memory_line: "\(.mem_avail_gb) GB free, needs \(.min_mem_gb)",
            load_line: "\(.load1), stays under \(.max_load)"}' <<<"$line" 2>/dev/null) || return 0
    "$plugin/bin/batch-record" batch_capacity "$attrs" >/dev/null 2>&1
}

if [[ $mode == stop ]]; then
    send
    rm -f "$f"
    [[ ! -e $builds/$id ]] || : >"$builds/$id" # after the step file goes: a tick still sending looks for it
else
    (send) </dev/null >/dev/null 2>&1 &
    disown 2>/dev/null || true
fi
exit 0
