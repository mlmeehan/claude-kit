"""Escaped defects (GLOSSARY.md): what came back of a merged round within 14 days, read from GitHub. bin/batch-tally is
its caller, and keeps them in the round's escalations file (lib/escalations.py) under `defects`:

  {"merged_at", "until", "tried_at", "read_at", "found": [{"kind", "issue" or "pr", "by", "at"}]}

  merges(rounds)             {issue: [when a round merged it]}, to tell whose a defect is
  due(defects, at)           whether to read a round that merged at `at` now: once a day, and once after the 14 days
  read(rec, at, merges)      one read of GitHub, one call

A defect is one of four kinds, and judged by when it happened, not by how things stand now:

  reopened   a merged issue was reopened, even if it was closed again since
  reverted   a merged PR that says `Reverts #<the round's PR>`, as GitHub's own button writes it, or a commit on the
             branch that says `This reverts commit <its merge>`
  named      a new bug issue (a label with the word bug or regression in it, or the issue type Bug) gives the issue, or
             the round's PR, as its cause, in the words of CAUSE. One that only mentions it doesn't count
  unfixed    a new bug issue says the fault is still there after it, in the words of UNFIXED: the merged fix didn't work

Each merged issue counts once, whatever came back of it, and so does the round's PR; one bug counts once, against the
issue when it names both. With one issue in the round, its PR is that issue. An issue reopened after the PR was reverted
is part of the revert. An issue merged again by a later round is that round's from then on.
"""
import json
import re
import subprocess
import time

import rounds
from common import GH, ROOT

WITHIN_S = 14 * 86400
EVERY_S = 20 * 3600     # between two reads of one round
AGAIN_S = 3600          # after one that failed
KINDS = ("reopened", "reverted", "named", "unfixed")
BUG = re.compile(r"\b(bug|regression)\b", re.I)
# "since #12" is how bugs often say it ("Since #12 the total is wrong"): it counts in a bug issue only, as all these do.
CAUSE = re.compile(r"\b(?:(?:caused by|regress(?:ion|ed) (?:from|of|in|by|since|after)|introduced (?:by|in|with)|broken? (?:by|in|since|with|after)|since)\s*:?|cause\s*(?::| is| was))\s+"
                   r"(?:(?:the )?(?:merge of|pr|pull request|issue) )?(#\d+(?:(?:, | and | & |, and )#\d+)*)", re.I)
REF = r"(?:(?:the )?(?:fix in|fix for|merge of|pr|pull request|issue) )?(#\d+)\b"
UNFIXED = re.compile("|".join((
    rf"\bstill (?!works?\b|pass(?:es)?\b|true\b)[^.\n#]{{0,60}}?\b(?:after|despite|even with) {REF}",
    rf"\b(?:persists?|remains?|recurs?|happens again|came back|is back) (?:even )?(?:after|despite) {REF}",
    rf"\b(?:not|\w+n't|never) (?:fully |completely |really )?(?:fixed|solved|resolved) (?:by|in|with) {REF}",
    r"(#\d+)(?:'s fix)? (?:did not|didn't|does not|doesn't) (?:fully |completely |really )?(?:fix|solve|resolve)\b")), re.I)
NOT = re.compile(r"(?:\bnot|n't|\bnever)(?: (?:a|the))?\s*$", re.I)
QUERY = """query($o:String!,$r:String!,$pr:Int!,$since:DateTime!){repository(owner:$o,name:$r){nameWithOwner
 pr:pullRequest(number:$pr){mergedAt baseRefName mergeCommit{oid} timelineItems(itemTypes:[CROSS_REFERENCED_EVENT],first:100,since:$since){nodes{...ref}}}
 %s}}
fragment events on Issue{timelineItems(itemTypes:[REOPENED_EVENT,CROSS_REFERENCED_EVENT],first:100,since:$since){nodes{... on ReopenedEvent{createdAt} ...ref}}}
fragment ref on CrossReferencedEvent{isCrossRepository source{__typename ... on PullRequest{number mergedAt baseRefName body}
 ... on Issue{number createdAt body issueType{name} labels(first:50){nodes{name}}}}}"""


def merges(many):
    """many: [(record, when it merged or None)]."""
    out = {}
    for rec, at in many:
        if at is not None:
            for n in merged_issues(rec):
                out.setdefault(n, []).append(at)
    return out


def merged_issues(rec):
    return [i["issue"] for i in rounds.dicts(rec.get("issues")) if i.get("outcome") == "merged"]


def over(d):
    """Whether the 14 days are over and were read to their end: nothing can be added."""
    return bool(d and d.get("read_at") is not None and d["read_at"] >= d["until"])


def due(d, now=None):
    now = time.time() if now is None else now
    if not d:
        return True
    if over(d):
        return False
    ok = d.get("read_at") is not None and d["read_at"] == d["tried_at"]
    return now - d["tried_at"] >= (AGAIN_S if not ok else EVERY_S) or (ok and now >= d["until"])


def plain(body, repo):
    """An issue's own words: no code, quote or comment, its repository's links as #<n>, no emphasis."""
    s = re.sub(r"<!--.*?-->|```.*?(?:```|\Z)|~~~.*?(?:~~~|\Z)", " ", str(body or ""), flags=re.S)
    s = "\n".join(x for x in s.splitlines() if not x.lstrip().startswith(">"))
    s = re.sub(rf"https://github\.com/{re.escape(repo)}/(?:issues|pull)/(\d+)\b", r"#\1", re.sub(r"`[^`\n]*`", " ", s), flags=re.I)
    return re.sub(r"[ \t]*\n[ \t]*", "\n", re.sub(r"\*|(?<!\w)_|_(?!\w)", "", s))


def causes(body, repo):
    """The numbers an issue's body gives as its cause."""
    s, out = plain(body, repo), set()
    for m in CAUSE.finditer(s):
        if not NOT.search(s[max(0, m.start() - 12):m.start()]):
            out.update(int(n) for n in re.findall(r"#(\d+)", m.group(1)))
    return out


def unfixed(body, repo):
    """The numbers an issue's body says didn't fix it."""
    return {int(n[1:]) for m in UNFIXED.finditer(plain(body, repo).replace("\u2019", "'")) for n in m.groups() if n}


def is_bug(x):
    names = [str(n.get("name")) for n in rounds.dicts((x.get("labels") or {}).get("nodes"))] + [str((x.get("issueType") or {}).get("name"))]
    return any(BUG.search(n) for n in names)


def ask(pr, issues, since):
    """The repository's side, as QUERY gives it. An issue that is gone is null there, which gh calls an error."""
    each = " ".join(f"i{n}:issue(number:{n}){{...events}}" for n in issues)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(since))
    out = subprocess.run([GH, "api", "graphql", "-F", "o={owner}", "-F", "r={repo}", "-F", f"pr={pr}", "-f", f"since={stamp}", "-f", f"query={QUERY % each}"],
                         capture_output=True, text=True, cwd=ROOT, timeout=20)
    try:
        v = json.loads(out.stdout)["data"]["repository"]
    except (ValueError, KeyError, TypeError):
        v = None
    if not isinstance(v, dict) or not isinstance(v.get("pr"), dict):
        raise OSError(f"PR #{pr}: {(out.stderr.strip() or 'no answer').splitlines()[0][:200]}")
    return v


def reverts_on(base, oid):
    """When a commit that reverts oid reached the branch, as this checkout last fetched it: one pushed with no PR."""
    if not (isinstance(oid, str) and re.fullmatch(r"[0-9a-f]{40}", oid) and isinstance(base, str) and base and not base.startswith("-")):
        return []
    out = subprocess.run(["git", "log", f"refs/remotes/origin/{base}", f"^{oid}", "-F", f"--grep=This reverts commit {oid}", "--format=%ct"],
                         capture_output=True, text=True, cwd=ROOT, timeout=20)
    return [int(x) for x in out.stdout.split()] if out.returncode == 0 else []


def nodes(x):
    return rounds.dicts(((x or {}).get("timelineItems") or {}).get("nodes"))


def read(rec, at, merged, now=None):
    """The round's defects so far. at: when the round merged, as its record has it; GitHub's own time wins."""
    now = time.time() if now is None else now
    pr, mine = rec["pr"], merged_issues(rec)
    v = ask(pr, mine, at - 3600)
    repo = str(v.get("nameWithOwner"))
    at = rounds.ts(v["pr"].get("mergedAt") or "") or at
    until = at + WITHIN_S

    def ends(n):
        # The next round that merged the issue has what comes after. An hour apart: one merge has two clocks here.
        return min([t for t in merged.get(n, []) if t > at + 3600] + [until])

    one, found, bugs = mine[0] if len(mine) == 1 else None, {}, {}

    def add(kind, n, by, t):
        key = n if n != pr else one if one is not None else pr
        if t is not None and at < t <= (until if key == pr else ends(key)) and (key not in found or t < found[key]["at"]):
            found[key] = {"kind": kind, "issue": key if key != pr else None, "pr": pr if key == pr else None, "by": by, "at": round(t, 1)}

    base = v["pr"].get("baseRefName")
    for x in [x.get("source") for x in nodes(v["pr"]) if not x.get("isCrossRepository")]:
        if isinstance(x, dict) and x.get("__typename") == "PullRequest" and x.get("mergedAt") and x.get("baseRefName") == base \
                and re.search(rf"^\W*reverts (?:{re.escape(repo)})?#{pr}\b", plain(x.get("body"), repo), re.I | re.M):
            add("reverted", pr, x.get("number"), rounds.ts(x["mergedAt"]))
    for t in reverts_on(base, (v["pr"].get("mergeCommit") or {}).get("oid")):
        add("reverted", pr, None, t)
    reverted = found.get(one if one is not None else pr, {}).get("at")
    for n in mine:
        for x in nodes(v.get(f"i{n}")):
            t = rounds.ts(x.get("createdAt") or "")
            if t is not None and not (reverted is not None and t >= reverted):
                add("reopened", n, None, t)
    for n in [*mine, pr]:
        for x in [x.get("source") for x in nodes(v["pr"] if n == pr else v.get(f"i{n}")) if not x.get("isCrossRepository")]:
            if isinstance(x, dict) and x.get("__typename") == "Issue" and x.get("number") not in mine and is_bug(x):
                kind = "named" if n in causes(x.get("body"), repo) else "unfixed" if n in unfixed(x.get("body"), repo) else None
                if kind:
                    bugs.setdefault(x["number"], (kind, n, rounds.ts(x.get("createdAt") or "")))  # the issue before the PR
    for by, (kind, n, t) in sorted(bugs.items()):
        add(kind, n, by, t)
    return {"merged_at": round(at, 1), "until": round(until, 1), "tried_at": round(now, 1), "read_at": round(now, 1),
            "found": sorted(found.values(), key=lambda x: (x["at"], x["issue"] or x["pr"]))}
