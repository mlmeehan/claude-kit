#!/usr/bin/env python3
"""The docs mirror's manifest, docs/claude-code/MANIFEST.json: one entry per page, with its SHA-256, size, when the
mirror first had it and when its content last changed, and the server's Last-Modified header when it was fetched.

  manifest.py update DEST HEADERS_DIR   after a sync: adds new pages, records changed ones (by hash), drops removed ones
  manifest.py verify DEST               checks every page against the manifest: missing, changed or unlisted files

Each entry:
  {"path", "url", "sha256", "bytes", "created", "updated", "source_last_modified"}
created and updated are UTC times (ISO 8601) of the sync that first saw the page and the sync that last saw its content
change. source_last_modified is the server's Last-Modified header at the last fetch, which may mark the site's deploy
rather than the page's own edit. The pages are compared by hash, so an unchanged page keeps its updated time.

update exits 0. verify prints each problem and exits 1 when there is any, 0 when every file matches.
"""
import hashlib
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

BASE = "https://code.claude.com/docs/en/"
SKIP = {"INDEX.md", "MANIFEST.json"}


def sha256(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def pages(dest):
    return sorted(str(p.relative_to(dest)) for p in dest.rglob("*.md") if p.name not in SKIP or p.parent != dest)


def load(dest):
    try:
        return json.loads((dest / "MANIFEST.json").read_text())
    except FileNotFoundError:
        return {"files": {}}


def iso(ts):
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def header(headers, rel):
    try:
        for line in (headers / (rel + ".h")).read_text(errors="replace").splitlines():
            k, _, v = line.partition(":")
            if k.strip().lower() == "last-modified":
                return v.strip()
    except FileNotFoundError:
        pass
    return None


def update(dest, headers):
    old = load(dest).get("files", {})
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    files = {}
    for rel in pages(dest):
        p = dest / rel
        digest, prev = sha256(p), old.get(rel)
        # A page the manifest never had: a first manifest dates it by the file's own time, later ones by this sync.
        first = iso(p.stat().st_mtime) if not old else now
        files[rel] = {
            "path": rel,
            "url": BASE + rel,
            "sha256": digest,
            "bytes": p.stat().st_size,
            "created": prev["created"] if prev else first,
            "updated": prev["updated"] if prev and prev["sha256"] == digest else (now if prev else first),
            "source_last_modified": header(headers, rel) or (prev or {}).get("source_last_modified"),
        }
    out = {
        "source": "https://code.claude.com/docs/llms.txt",
        "synced_at": now,
        "page_count": len(files),
        "files": files,
    }
    (dest / "MANIFEST.json").write_text(json.dumps(out, indent=1, sort_keys=False) + "\n")


def verify(dest):
    m = load(dest).get("files", {})
    if not m:
        print(f"verify: no manifest in {dest}")
        return 1
    bad = 0
    for rel, e in m.items():
        p = dest / rel
        if not p.is_file():
            print(f"missing: {rel}")
            bad += 1
        elif sha256(p) != e["sha256"]:
            print(f"changed: {rel}")
            bad += 1
    for rel in pages(dest):
        if rel not in m:
            print(f"unlisted: {rel}")
            bad += 1
    print(f"verify: {len(m)} pages, {bad} problems")
    return 1 if bad else 0


def main(argv):
    if len(argv) == 3 and argv[0] == "update":
        update(Path(argv[1]), Path(argv[2]))
        return 0
    if len(argv) == 2 and argv[0] == "verify":
        return verify(Path(argv[1]))
    sys.stderr.write("usage: manifest.py update DEST HEADERS_DIR | verify DEST\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
