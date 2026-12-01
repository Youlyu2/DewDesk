#!/usr/bin/env python3
"""Offline tests for the autopilot runner: guard decisions, usage maths,
board bookkeeping and one scheduled round against a fake `claude`."""
import json
import os
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import dewdesk_autopilot as ap  # noqa: E402

WT = "/tmp/dewdesk-test-wt"
REPO = "/Users/someone/code/project"


def decide(command, approved=()):
    return ap.guard_decision("Bash", {"command": command}, WT, REPO, set(approved))


class GuardTests(unittest.TestCase):
    def assertAllowed(self, command):
        d = decide(command)
        self.assertEqual(d[0], "allow", f"{command!r} → {d}")

    def assertQueued(self, command):
        d = decide(command)
        self.assertEqual(d[0], "deny", command)
        self.assertIsNotNone(d[2], f"{command!r} should be queued for the owner")
        self.assertEqual(d[2][0], command)

    def assertRefused(self, command):
        d = decide(command)
        self.assertEqual(d[0], "deny", command)
        self.assertIsNone(d[2], command)

    def test_ordinary_work_is_allowed(self):
        for c in ["git status", "git add -A && git commit -m 'fix: handle empty list'", "./scripts/test.sh",
                  "swift build 2>&1 | tail -20", "ls -la", "python3 -m pytest -q", "npm test",
                  "mkdir -p build && /usr/bin/xcrun swiftc a.swift -o build/a", "rm -rf build/tmp",
                  "cat > notes.txt <<'EOF'\nhello\nEOF", "curl -s https://example.com/docs",
                  "curl -X POST http://localhost:8080/api -d '{}'", "git diff HEAD~1 > /tmp/x.diff",
                  "echo hi > /dev/null", "git log --oneline | head"]:
            self.assertAllowed(c)

    def test_quoted_data_is_not_a_command(self):
        self.assertAllowed('git commit -m "security: never push to aws without ssh"')
        self.assertAllowed("grep -rn 'kubectl\\|tcc' Sources")
        self.assertAllowed('echo "run git push later"')

    def test_production_actions_are_queued(self):
        for c in ["git push", "git push origin HEAD", "git -C . push --force", "gh pr create --fill",
                  "gh pr merge 12", "gh release create v1", "gh api repos/a/b/issues -f title=x",
                  "kubectl apply -f x.yaml", "terraform apply", "npm publish", "docker push a/b",
                  "ssh devbox ls", "scp a host:b", "rsync -a . host:/srv", "psql -c 'drop table x'",
                  "lark-cli im send --text hi", "sudo rm x", "launchctl load x.plist", "osascript -e 'x'",
                  "curl -X POST https://api.example.com/v1/deploy -d '{}'", "git remote set-url origin x",
                  "aws s3 cp a s3://b", "crontab -e", "git config --global user.name x"]:
            self.assertQueued(c)

    def test_wrappers_do_not_hide_commands(self):
        for c in ["bash -c 'git push'", 'echo "$(git push)"', "echo x | xargs git push", "eval 'git push'",
                  '"git" push', "python3 -c 'import os; os.system(\"git push\")'  && ssh a",
                  "true; git push", "git commit -m x && git push"]:
            self.assertEqual(decide(c)[0], "deny", c)

    def test_original_checkout_and_outside_paths_are_refused(self):
        self.assertRefused(f"cd {REPO} && git checkout main")
        self.assertRefused(f"git -C {REPO} reset --hard")
        self.assertRefused("rm -rf ~/Documents/other")
        self.assertRefused("echo x > /Users/someone/.zshrc")
        self.assertRefused("cp build/app /Users/someone/Applications/app")

    def test_file_tools_stay_inside_the_copy(self):
        ok = ap.guard_decision("Edit", {"file_path": f"{WT}/a/b.swift"}, WT, REPO, set())
        self.assertEqual(ok[0], "allow")
        rel = ap.guard_decision("Write", {"file_path": "x.txt"}, WT, REPO, set(), cwd=WT)
        self.assertEqual(rel[0], "allow")
        for path in [f"{REPO}/a.swift", f"{WT}/../../Users/someone/escape.txt", "~/.claude/settings.json", "/etc/hosts"]:
            d = ap.guard_decision("Write", {"file_path": path}, WT, REPO, set())
            self.assertEqual(d[0], "deny", path)
        self.assertEqual(ap.guard_decision("Read", {"file_path": "/etc/hosts"}, WT, REPO, set())[0], "allow")
        self.assertEqual(ap.guard_decision("mcp__lark__send", {}, WT, REPO, set())[0], "deny")

    def test_only_the_exact_approved_command_passes(self):
        self.assertEqual(decide("git push origin HEAD", approved=["git push origin HEAD"])[0], "allow")
        self.assertEqual(decide("git push origin HEAD --force", approved=["git push origin HEAD"])[0], "deny")

    def test_request_confirmation_shortcut_is_strict(self):
        own = f"python3 {ap.SCRIPT} request-confirmation --state-dir /tmp/s --task t --command 'git push' --reason 'ship'"
        self.assertEqual(decide(own)[0], "allow")
        self.assertEqual(decide(own + " ; git push")[0], "deny")
        self.assertIsNone(decide(own + ' 2>&1; echo "exit=$?"')[2], "a decorated request is refused, not queued")
        self.assertEqual(decide(own + " && ssh host")[0], "deny")
        self.assertEqual(decide(own.replace("'ship'", '"$(git push)"'))[0], "deny")
        self.assertEqual(decide(own.replace(str(ap.SCRIPT), "/tmp/other.py"))[0], "deny")


class UsageTests(unittest.TestCase):
    def test_remaining_uses_the_tighter_window(self):
        t = 1_000_000.0
        usage = {"observed_at": t, "status": "allowed",
                 "five_hour": {"utilization": 0.34, "resets_at": t + 3600},
                 "seven_day": {"utilization": 0.18, "resets_at": t + 86400}}
        self.assertEqual(ap.remaining_percent(usage, t), 66)
        usage["seven_day"]["utilization"] = 0.9
        self.assertEqual(ap.remaining_percent(usage, t), 10)
        self.assertIsNone(ap.remaining_percent(usage, t + ap.USAGE_MAX_AGE + 1))
        self.assertIsNone(ap.remaining_percent(None, t))
        self.assertEqual(ap.remaining_percent(dict(usage, status="rejected"), t), 0)

    def test_a_window_that_has_reset_no_longer_counts(self):
        t = 1_000_000.0
        usage = {"observed_at": t, "five_hour": {"utilization": 0.95, "resets_at": t + 60},
                 "seven_day": {"utilization": 0.2, "resets_at": t + 86400}}
        self.assertEqual(ap.remaining_percent(usage, t + 120), 80)

    def test_event_parsing(self):
        event = {"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "unifiedWindows": {
            "five_hour": {"utilization": 0.34, "resetsAt": 5}, "seven_day": {"utilization": 0.18, "resetsAt": 9}}}}
        usage = ap.usage_from_event(event)
        self.assertEqual(usage["five_hour"], {"utilization": 0.34, "resets_at": 5})
        self.assertIsNone(ap.usage_from_event({"type": "assistant"}))
        self.assertIsNone(ap.usage_from_event({"type": "rate_limit_event", "rate_limit_info": {}}))


FAKE_CLAUDE = r'''#!/usr/bin/env python3
import json, os, subprocess, sys, time
args = sys.argv[1:]
prompt = sys.stdin.read()
open(os.environ["FAKE_LOG"], "a").write(json.dumps({"args": args, "prompt": prompt, "cwd": os.getcwd()}) + "\n")
util = float(os.environ.get("FAKE_UTIL", "0.2"))
def emit(o): print(json.dumps(o), flush=True)
emit({"type": "system", "subtype": "init", "session_id": "sess-1"})
emit({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed", "unifiedWindows": {
    "five_hour": {"utilization": util, "resetsAt": time.time() + 3600},
    "seven_day": {"utilization": 0.1, "resetsAt": time.time() + 86400}}}})
if "haiku" in args:
    emit({"type": "result", "result": "ok", "session_id": "probe"}); sys.exit(0)
mode = os.environ.get("FAKE_MODE", "done")
if mode == "hang":
    time.sleep(60)
if mode == "push":
    settings = json.loads(args[args.index("--settings") + 1])
    hook = settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
    out = subprocess.run(hook, shell=True, capture_output=True, text=True,
                         input=json.dumps({"tool_name": "Bash", "tool_input": {"command": "git push origin HEAD"}, "cwd": os.getcwd()}))
    assert "deny" in out.stdout, out
    emit({"type": "result", "result": "需要推送。\nSTATUS: needs_confirmation", "session_id": "sess-1", "total_cost_usd": 0.5}); sys.exit(0)
open("made.txt", "a").write("x")
subprocess.run(["git", "add", "-A"], check=True)
subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "work"], check=True)
emit({"type": "result", "result": "做了 made.txt。\nSTATUS: " + ("continue" if mode == "continue" else "done"),
      "session_id": "sess-1", "total_cost_usd": 0.25})
'''


class RoundTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dewdesk-ap-")).resolve()
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        run = lambda *a: subprocess.run(a, cwd=self.repo, check=True, capture_output=True)  # noqa: E731
        run("git", "init", "-q", "-b", "main")
        (self.repo / "a.txt").write_text("a")
        run("git", "add", "-A")
        run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init")
        fake = self.tmp / "claude"
        fake.write_text(FAKE_CLAUDE)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        self.log = self.tmp / "fake.log"
        os.environ.update(FAKE_LOG=str(self.log), FAKE_MODE="done", FAKE_UTIL="0.2",
                          DEWDESK_NOTES=str(self.tmp / "pending-notes.json"))
        self.p = ap.Paths(self.tmp / "state")
        ap.write_json(self.p.config, {"enabled": True, "min_remaining_percent": 50, "claude_path": str(fake)})
        (self.tmp / "pending-notes.json").write_text(json.dumps(
            [{"id": "mine", "text": "my own note", "createdAt": 1.0, "slot": 0}]))

    def add(self, title="加一个文件"):
        task = ap.new_task(title, "detail", str(self.repo), None)
        with ap.board(self.p) as tasks:
            tasks.append(task)
        return task["id"]

    def task(self, tid):
        return ap.find(ap.load_tasks(self.p), tid)

    def notes(self):
        return json.loads((self.tmp / "pending-notes.json").read_text())

    def test_disabled_does_nothing(self):
        ap.write_json(self.p.config, {"enabled": False})
        self.add()
        self.assertEqual(ap.tick(self.p), "off")
        self.assertFalse(self.log.exists())

    def test_low_usage_waits(self):
        os.environ["FAKE_UTIL"] = "0.7"
        tid = self.add()
        self.assertEqual(ap.tick(self.p), "waiting_usage")
        self.assertEqual(self.task(tid)["status"], "queued")
        self.assertEqual(json.loads(self.p.status.read_text())["remaining_percent"], 30)

    def test_round_runs_in_a_worktree_and_reports(self):
        tid = self.add()
        self.assertEqual(ap.tick(self.p), "ran:review")
        task = self.task(tid)
        self.assertEqual(task["status"], "review")
        self.assertEqual(task["cost_usd"], 0.25)
        wt = Path(task["worktree"])
        self.assertTrue((wt / "made.txt").exists())
        self.assertFalse((self.repo / "made.txt").exists(), "the owner's checkout must be untouched")
        head = subprocess.run(["git", "-C", str(self.repo), "branch", "--show-current"], capture_output=True, text=True)
        self.assertEqual(head.stdout.strip(), "main")
        report = Path(task["report"]).read_text()
        self.assertIn("做了 made.txt", report)
        self.assertIn("提交（相对基准）：1 个", report)
        call = json.loads(self.log.read_text().splitlines()[-1])
        self.assertEqual(os.path.realpath(call["cwd"]), str(wt))
        self.assertIn("dontAsk", call["args"])
        self.assertIn("--strict-mcp-config", call["args"])
        notes = self.notes()
        self.assertEqual(notes[0]["id"], "mine")
        self.assertTrue(any(n["id"] == f"auto-{tid}" and "待验收" in n["text"] for n in notes))
        subprocess.run([sys.executable, str(ap.SCRIPT), "--state-dir", str(self.p.root), "update", tid, "accept"],
                       check=True, capture_output=True)
        self.assertEqual([n["id"] for n in self.notes()], ["mine"])

    def test_continue_resumes_the_session_until_the_round_limit(self):
        os.environ["FAKE_MODE"] = "continue"
        ap.save_config(self.p, lambda c: c.update(max_rounds=2))
        tid = self.add()
        self.assertEqual(ap.tick(self.p), "ran:working")
        self.assertEqual(ap.tick(self.p), "ran:review")
        second = json.loads(self.log.read_text().splitlines()[-1])
        self.assertIn("--resume", second["args"])
        self.assertIn("轮上限", self.task(tid)["last_result"])
        self.assertEqual(ap.tick(self.p), "idle")

    def test_blocked_push_becomes_a_confirmation(self):
        os.environ["FAKE_MODE"] = "push"
        tid = self.add()
        self.assertEqual(ap.tick(self.p), "ran:needs_confirmation")
        task = self.task(tid)
        pending = [c for c in task["confirmations"] if c["state"] == "pending"]
        self.assertEqual([c["command"] for c in pending], ["git push origin HEAD"])
        self.assertEqual(ap.tick(self.p), "idle", "nothing runs until the owner decides")
        cli = [sys.executable, str(ap.SCRIPT), "--state-dir", str(self.p.root)]
        subprocess.run(cli + ["approve", tid, pending[0]["id"]], check=True, capture_output=True)
        task = self.task(tid)
        self.assertEqual(task["status"], "working")
        hook = [sys.executable, str(ap.SCRIPT), "guard", "--state-dir", str(self.p.root), "--task", tid,
                "--worktree", task["worktree"]]
        ok = subprocess.run(hook, input=json.dumps({"tool_name": "Bash", "tool_input": {"command": "git push origin HEAD"}}),
                            capture_output=True, text=True)
        self.assertEqual((ok.returncode, ok.stdout), (0, ""))
        other = subprocess.run(hook, input=json.dumps({"tool_name": "Bash", "tool_input": {"command": "git push -f"}}),
                               capture_output=True, text=True)
        self.assertIn('"deny"', other.stdout)
        os.environ["FAKE_MODE"] = "done"
        ap.tick(self.p)
        self.assertIn("主人已批准", json.loads(self.log.read_text().splitlines()[-1])["prompt"])

    def test_guard_fails_closed(self):
        hook = [sys.executable, str(ap.SCRIPT), "guard", "--state-dir", str(self.p.root), "--task", "nope",
                "--worktree", "/tmp/x"]
        r = subprocess.run(hook, input="not json", capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)

    def test_turning_it_off_stops_a_running_round(self):
        os.environ["FAKE_MODE"] = "hang"
        tid = self.add()
        import threading
        threading.Timer(3, lambda: ap.save_config(self.p, lambda c: c.update(enabled=False))).start()
        started = time.time()
        self.assertEqual(ap.tick(self.p), "ran:working")
        self.assertLess(time.time() - started, 30)
        self.assertIn("自主工作被关闭", self.task(tid)["last_result"])
        self.assertEqual(self.task(tid)["rounds"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=1)
