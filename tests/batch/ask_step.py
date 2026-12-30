"""The panel's short ask command against a synthetic workflow journal."""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zlib


PANEL = Path(__file__).resolve().parents[2] / "plugins/batch/bin/batch-panel"
BATCH = "2026-12-05-1"


class Ask(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.dir = self.root / "projects/p/session/subagents/workflows/wf"
        self.dir.mkdir(parents=True)
        (self.root / "settings").touch()
        self.panel = self.root / "state/panel.json"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("BATCH_")}
        self.env.update(BATCH_ROOT=str(self.root), BATCH_SETTINGS=str(self.root / "settings"),
                        BATCH_STATE=str(self.panel.parent), BATCH_GH="/bin/false",
                        CLAUDE_CONFIG_DIR=str(self.root), CLAUDE_CODE_SESSION_ID="session")
        self.entries = [{"type": "started", "key": "a", "label": "batch id"},
                        {"type": "result", "key": "a", "result": {"out": BATCH}},
                        {"type": "started", "key": "b", "label": "ask #12", "phase": "Triage", "agentId": "c"}]
        self.question = "it's a question $(false) ✓" * 800
        raw = json.dumps({"batch": BATCH, "questions": [{"id": "q", "question": self.question}]},
                         ensure_ascii=False).encode()
        self.total = f"{len(raw)}:{zlib.crc32(raw):08x}"
        self.arg = f"ask --issue 12 --from-step {BATCH} --sum {self.total}"
        self.meta = dict(agentType="batch:batch-command", inWorkflowRun=True, workflowPhase="Triage")
        self.prompt = (f"[Workflow harness — computed task]\n  [batch-step batch={BATCH} phase=Triage label=ask_#12 issue=12 model=haiku effort=low parallel=2]\n"
                       f"  Run exactly this one command, its arguments unchanged:\n  batch-panel {self.arg}\n"
                       f"  Step data (do not type): --b64 '{base64.b64encode(raw).decode()}' --sum {self.total}")
        self.row = dict(type="user", message=dict(content=self.prompt), agentId="c", sessionId="session", cwd=str(self.root))

    def invoke(self, status=65, args=None):
        (self.dir / "journal.jsonl").write_text("".join(json.dumps(e) + "\n" for e in self.entries))
        (self.dir / "agent-c.meta.json").write_text(json.dumps(self.meta))
        (self.dir / "agent-c.jsonl").write_text('{"type":"user","message":{"content":"setup"}}\n' + json.dumps(self.row))
        r = subprocess.run([str(PANEL), *(args or self.arg).split()], cwd=self.root, env=self.env, text=True,
                           capture_output=True, timeout=10)
        self.assertEqual(r.returncode, status, r.stderr)
        self.assertNotIn(self.question, r.stdout + r.stderr)
        self.assertEqual(self.panel.exists(), status == 0)

    def test_exact_bytes_from_tagged_user_row(self):
        self.invoke(0)
        q = json.loads(self.panel.read_text())["issues"]["12"]["questions"]
        self.assertEqual([x["question"] for x in q], [self.question])

    def test_missing_session_marks_fallback(self):
        del self.env["CLAUDE_CODE_SESSION_ID"]
        self.invoke(66)

    def test_replay_and_wrong_target(self):
        self.invoke(args=self.arg.replace("issue 12", "issue 13"))
        self.invoke(args=self.arg.replace(BATCH, "2026-12-05-2"))
        self.entries.append({"type": "result", "key": "b"})
        self.invoke()

    def test_tampering_and_ambiguity(self):
        self.row["message"]["content"] = self.prompt.replace("--b64 'e", "--b64 'f")
        self.invoke()
        self.row["message"]["content"] = self.prompt
        self.entries.append({**self.entries[-1], "key": "d"})
        self.invoke()

    def test_identity_checks(self):
        for field in ("agentId", "sessionId", "cwd"):
            was = self.row[field]
            self.row[field] = "other"
            self.invoke()
            self.row[field] = was
        self.meta["agentType"] = "batch:batch-reader"
        self.invoke()


if __name__ == "__main__":
    unittest.main()
