#!/usr/bin/env python3
"""Offline tests for the autopilot runner: guard decisions, usage maths,
board bookkeeping and one scheduled round against a fake `claude`."""
import json
import os
import shutil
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

    def test_a_tool_name_in_a_path_or_pattern_is_not_the_tool(self):
        for c in [f'cd "{WT}" && cat clients/tcc/payment_core.go model/dtm/a.go; '
                  'grep -rn "EmbeddingConfig\\|GetIPVec" --include=*.go . | grep -v kitex_gen',
                  "gofmt -l service/task clients/tcc; git diff --stat",
                  "go test ./clients/tcc/... 2>&1 | grep -i tcc | tail -5", "go vet ./clients/tcc",
                  "ls clients/tcc docs/security", "git add clients/tcc && git commit -m 'tcc: add model key'",
                  "git log --oneline -- clients/tcc", "grep -rn tcc . | wc -l", "rm -rf build/aws",
                  "go get github.com/aws/aws-sdk-go", "which ssh", "cat docs/ssh.md | head"]:
            self.assertAllowed(c)

    def test_a_tool_that_would_run_is_still_queued(self):
        for c in ["tcc get embedding_config", "./bin/tcc publish", "cd clients/tcc && tcc publish",
                  "FOO=1 aws s3 ls", "env FOO=1 ssh host", "time ssh host", "nohup /usr/bin/ssh host",
                  "npx vercel deploy", "cat a.txt | ssh host tee b.txt", "if true; then ssh host; fi",
                  "(cd x && ssh host)", "python3 deploy.py 'ssh host'", "git bisect run ssh host",
                  "git submodule foreach 'ssh host'", "find . -name '*.sh' -execdir ssh host {} +",
                  "find . -exec ssh {} \\;", "cat a.txt > >(ssh host)", "make deploy SSH=ssh",
                  "tee out.txt <<EOF\nssh host\nEOF"]:
            self.assertQueued(c)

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
hook = json.loads(args[args.index("--settings") + 1])["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
if "--scout" in hook:
    def ask(tool, tool_input):
        return subprocess.run(hook, shell=True, capture_output=True, text=True, input=json.dumps(
            {"tool_name": tool, "tool_input": tool_input, "cwd": os.getcwd()})).stdout
    assert ask("Read", {"file_path": "alpha/a.txt"}) == "" and ask("Grep", {"pattern": "x"}) == "", "reading is allowed"
    assert "deny" in ask("Bash", {"command": "ls"}) and "deny" in ask("Write", {"file_path": "x"}), "nothing else is"
    verdict = os.environ.get("FAKE_SCOUT", "2")
    said = {"skip": "这是要去飞书回消息的事，改代码推进不了。\nSTATUS: skip", "blocked": "分不清是哪个仓库。\nSTATUS: blocked",
            "bogus": "应该是别处的仓库。\nREPO: 9\nSTATUS: ready"}.get(
        verdict, "相关代码在这个仓库的 b.txt。\nREPO: " + verdict + "\nBASE: no-such-branch\nSTATUS: ready")
    emit({"type": "result", "result": said, "session_id": "scout-1", "total_cost_usd": 0.1}); sys.exit(0)
mode = os.environ.get("FAKE_MODE", "done")
if mode == "hang":
    time.sleep(60)
if mode == "push":
    out = subprocess.run(hook, shell=True, capture_output=True, text=True,
                         input=json.dumps({"tool_name": "Bash", "tool_input": {"command": "git push origin HEAD"}, "cwd": os.getcwd()}))
    assert "deny" in out.stdout, out
    emit({"type": "result", "result": "需要推送。\nSTATUS: needs_confirmation", "session_id": "sess-1", "total_cost_usd": 0.5}); sys.exit(0)
if mode == "ask":
    emit({"type": "result", "result": "修好了，但有一件事要你定。\nASK: 要不要开启严格校验？我建议开。\nSTATUS: needs_confirmation",
          "session_id": "sess-1", "total_cost_usd": 0.1}); sys.exit(0)
if mode == "skip":
    emit({"type": "result", "result": "这件事要在飞书里回复对方，改代码推进不了。\nSTATUS: skip",
          "session_id": "sess-1", "total_cost_usd": 0.05}); sys.exit(0)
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
        os.environ.update(FAKE_LOG=str(self.log), FAKE_MODE="done", FAKE_UTIL="0.2", FAKE_SCOUT="2",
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

    def test_a_question_is_answered_in_words_not_run_as_a_command(self):
        os.environ["FAKE_MODE"] = "ask"
        tid = self.add()
        self.assertEqual(ap.tick(self.p), "ran:needs_confirmation")
        asked = [c for c in self.task(tid)["confirmations"] if c["state"] == "pending"]
        self.assertEqual([(c["command"], c["reason"], c["tool"]) for c in asked],
                         [("", "要不要开启严格校验？我建议开。", "question")])
        self.assertEqual(self.task(tid)["last_summary"], "修好了，但有一件事要你定。")
        self.assertIn("要不要开启严格校验", [n for n in self.notes() if n["id"] == f"auto-{tid}"][0]["text"])
        # Agreeing tells it so, in words.
        self.cli("approve", tid, asked[0]["id"], check=True)
        self.assertEqual(ap.tick(self.p), "ran:needs_confirmation")
        prompt = json.loads(self.log.read_text().splitlines()[-1])["prompt"]
        self.assertIn("你上一轮请主人决定的事（要不要开启严格校验？我建议开。）：主人同意，按你建议的做", prompt)
        self.assertNotIn("可以执行这条确切命令", prompt)
        # A reply in words is the answer: no separate approval needed.
        self.cli("update", tid, "note", "--text", "先不开，只记日志", check=True)
        task = self.task(tid)
        self.assertEqual((task["status"], [c["state"] for c in task["confirmations"]]), ("working", ["approved", "answered"]))
        self.assertEqual([n["id"] for n in self.notes()], ["mine"], "nothing is waiting for the owner any more")
        os.environ["FAKE_MODE"] = "done"
        self.assertEqual(ap.tick(self.p), "ran:review")
        prompt = json.loads(self.log.read_text().splitlines()[-1])["prompt"]
        self.assertIn("主人的答复见下面的补充", prompt)
        self.assertIn("- 主人补充：先不开，只记日志", prompt)
        # A queued command is different: words do not let it through.
        os.environ["FAKE_MODE"] = "push"
        other = self.add("要推送的任务")
        self.assertEqual(ap.tick(self.p), "ran:needs_confirmation")
        self.cli("update", other, "note", "--text", "可以推", check=True)
        self.assertEqual(self.task(other)["status"], "needs_confirmation")
        self.assertEqual([c["state"] for c in self.task(other)["confirmations"]], ["pending"])

    def test_project_links_are_optional_labels(self):
        cli = [sys.executable, str(ap.SCRIPT), "--state-dir", str(self.p.root)]
        plain = self.add()
        self.assertIsNone(self.task(plain)["project"])
        self.assertIsNone(self.task(plain)["parent_session"])
        out = subprocess.run(cli + ["add", "--title", "带项目的任务", "--repo", str(self.repo), "--project", "group-7",
                                    "--parent-session", "local_abc"], check=True, capture_output=True, text=True)
        tid = json.loads(out.stdout)["id"]
        self.assertEqual((self.task(tid)["project"], self.task(tid)["parent_session"]), ("group-7", "local_abc"))
        subprocess.run(cli + ["update", plain, "link", "--project", "group-9"], check=True, capture_output=True)
        self.assertEqual((self.task(plain)["project"], self.task(plain)["parent_session"]), ("group-9", None))
        subprocess.run(cli + ["update", tid, "link", "--parent-session", ""], check=True, capture_output=True)
        self.assertEqual((self.task(tid)["project"], self.task(tid)["parent_session"]), ("group-7", None))
        self.assertEqual(self.task(tid)["status"], "queued", "linking never changes what the task is doing")
        bad = subprocess.run(cli + ["update", tid, "link", "--project", "a\nb"], capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)
        nothing = subprocess.run(cli + ["update", tid, "link"], capture_output=True, text=True)
        self.assertNotEqual(nothing.returncode, 0)
        # A board written before these fields existed still loads and runs.
        with ap.board(self.p) as tasks:
            for t in tasks:
                t.pop("project", None)
                t.pop("parent_session", None)
            tasks[:] = [t for t in tasks if t["id"] == plain]
        self.assertEqual(ap.tick(self.p), "ran:review")

    def cli(self, *args, **kw):
        return subprocess.run([sys.executable, str(ap.SCRIPT), "--state-dir", str(self.p.root), *args],
                              capture_output=True, text=True, **kw)

    def intake(self, items):
        return json.loads(self.cli("intake", input=json.dumps(items), check=True).stdout)

    def todo(self, note, title="修一个 bug", **more):
        return dict({"note": note, "title": title, "detail": "来自待办", "repo": str(self.repo), "priority": 1}, **more)

    def test_todos_are_taken_a_couple_at_a_time_and_only_once(self):
        offered = [self.todo("n1", priority=2, project="cg-1", parent_session="local_x"), self.todo("n2"), self.todo("n3")]
        got = self.intake(offered)
        self.assertEqual([a["note"] for a in got["added"]], ["n1", "n2"])
        first, second = (self.task(a["id"]) for a in got["added"])
        self.assertEqual((first["source_note"], first["project"], first["parent_session"], first["priority"], first["status"]),
                         ("n1", "cg-1", "local_x", 2, "queued"))
        self.assertEqual(self.intake(offered)["added"], [], "one in hand, one on deck: no room for a third")
        self.cli("update", first["id"], "accept", check=True)
        self.assertEqual([a["note"] for a in self.intake(offered)["added"]], ["n3"], "a finished to-do is not taken again")
        self.cli("update", second["id"], "remove", check=True)
        self.assertEqual(self.intake(offered)["added"], [], "a to-do the owner took back stays theirs")
        self.assertEqual({k: v["state"] for k, v in ap.load_intake(self.p).items()},
                         {"n1": "done", "n2": "returned", "n3": "taken"})
        self.assertIsNone(self.task(self.add())["source_note"], "a typed-in task has no to-do behind it")
        # The owner can still hand a to-do over themselves, also one that came back.
        out = self.cli("add", "--title", "再试一次", "--repo", str(self.repo), "--source-note", "n2", check=True)
        again = json.loads(out.stdout)["id"]
        self.assertEqual(self.task(again)["source_note"], "n2")
        self.assertEqual((ap.load_intake(self.p)["n2"]["state"], ap.load_intake(self.p)["n2"]["task"]), ("taken", again))

    def test_intake_refuses_what_it_cannot_run(self):
        empty = self.tmp / "empty"
        (empty / "notes").mkdir(parents=True)
        got = self.intake([self.todo("auto-1201-abc"), self.todo("n4", repo=str(empty)), self.todo("n5", title=" "),
                           self.todo("n3", repo=str(Path.home())), "junk", self.todo("n6")])
        self.assertEqual([a["note"] for a in got["added"]], ["n6"])
        self.assertEqual(sorted(r["note"] for r in got["refused"]), ["n3", "n4", "n5"])
        self.assertEqual(list(ap.load_intake(self.p)), ["n6"], "a refused to-do can be offered again")

    def workspace(self):
        """A folder that is not a repository and holds two, one of them with a second worktree."""
        ws = self.tmp / "ws"
        for name in ("alpha", "beta"):
            (ws / name).mkdir(parents=True)
            run = lambda *a: subprocess.run(a, cwd=ws / name, check=True, capture_output=True)  # noqa: E731
            run("git", "init", "-q", "-b", "main")
            (ws / name / f"{name[0]}.txt").write_text(name)
            run("git", "add", "-A")
            run("git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init")
        subprocess.run(["git", "worktree", "add", "-q", "-b", "feature", str(ws / ".worktrees" / "alpha-feature")],
                       cwd=ws / "alpha", check=True, capture_output=True)
        (ws / ".cache" / "junk").mkdir(parents=True)
        (ws / ".cache" / "junk" / ".git").mkdir()
        return ws

    def branches(self, repo):
        return subprocess.run(["git", "-C", str(repo), "branch", "--list", "dewdesk-auto/*"],
                              capture_output=True, text=True).stdout.strip()

    def test_a_folder_that_holds_one_repository_names_it(self):
        (self.repo / "sub").mkdir()
        self.assertEqual(ap.resolve_place(str(self.repo / "sub")), (str(self.repo), None))
        only = self.tmp / "only"
        only.mkdir()
        shutil.copytree(self.repo, only / "inner")
        self.assertEqual(ap.resolve_place(str(only)), (str(only / "inner"), None))
        for bad in ("", "relative/path", str(self.tmp / "missing"), "/"):
            with self.assertRaises(SystemExit):
                ap.resolve_place(bad)

    def test_a_workspace_task_first_has_its_repository_chosen(self):
        ws = self.workspace()
        self.assertEqual(ap.resolve_place(str(ws)), (None, str(ws)))
        found = ap.workspace_repositories(str(ws))
        self.assertEqual([(r["name"], r["main"], r["default"], len(r["checkouts"])) for r in found],
                         [("alpha", str(ws / "alpha"), "HEAD", 2), ("beta", str(ws / "beta"), "HEAD", 1)])
        todo = self.todo("n1", title="给 beta 加一个文件")
        del todo["repo"]
        todo["folder"] = str(ws)
        tid = self.intake([todo])["added"][0]["id"]
        task = self.task(tid)
        self.assertEqual((task["repo"], task["workspace"], task["status"]), (None, str(ws), "queued"))
        self.assertEqual(ap.tick(self.p), "ran:scouted")
        asked = json.loads(self.log.read_text().splitlines()[-1])
        self.assertEqual(asked["cwd"], str(ws))
        self.assertIn("给 beta 加一个文件", asked["prompt"])
        rules = asked["args"][asked["args"].index("--append-system-prompt") + 1]
        self.assertIn(f"1. alpha —— 主检出 {ws / 'alpha'}，默认分支 HEAD，另有 1 个 worktree", rules)
        self.assertIn(f"2. beta —— 主检出 {ws / 'beta'}，默认分支 HEAD", rules)
        allowed = asked["args"][asked["args"].index("--allowedTools") + 1:asked["args"].index("--settings")]
        self.assertEqual(allowed, ["Read", "Glob", "Grep", "TodoWrite"], "choosing a repository only reads")
        task = self.task(tid)
        self.assertEqual((task["repo"], task["base_ref"], task["status"], task["rounds"], task["session_id"]),
                         (str(ws / "beta"), "HEAD", "queued", 0, None), "an unknown base falls back to the default")
        self.assertEqual(task["scout"], "相关代码在这个仓库的 b.txt。")
        self.assertIn("选定仓库 beta", task["last_result"])
        self.assertFalse(self.p.worktrees.exists(), "no copy is made before the repository is known")
        self.assertEqual(ap.tick(self.p), "ran:review")
        worked = json.loads(self.log.read_text().splitlines()[-1])
        self.assertNotIn("--resume", worked["args"])
        self.assertIn("选仓库时的判断", worked["prompt"])
        self.assertNotIn("STATUS: skip", worked["prompt"])
        task = self.task(tid)
        self.assertTrue((Path(task["worktree"]) / "b.txt").exists() and (Path(task["worktree"]) / "made.txt").exists())
        self.assertFalse((ws / "beta" / "made.txt").exists(), "the owner's checkout is untouched")
        self.assertEqual((self.branches(ws / "alpha"), "dewdesk-auto/" in self.branches(ws / "beta")), ("", True))
        report = Path(task["report"]).read_text()
        self.assertTrue("## 选仓库" in report and "- 副本：" in report and "## 第 1 轮" in report, report)

    def test_the_scout_may_name_a_checkout_and_only_listed_ones(self):
        ws = self.workspace()
        os.environ["FAKE_SCOUT"] = str(ws / ".worktrees" / "alpha-feature")
        named = ap.new_task("改 alpha", "", str(ws), None)
        with ap.board(self.p) as tasks:
            tasks.append(named)
        self.assertEqual(ap.tick(self.p), "ran:scouted")
        self.assertEqual(self.task(named["id"])["repo"], str(ws / "alpha"), "a worktree names its repository")
        with ap.board(self.p) as tasks:
            tasks.clear()
        for verdict, result in (("bogus", "没能确定该在哪个仓库做"), (str(self.repo), "没能确定该在哪个仓库做"),
                                ("blocked", "卡住了"), ("skip", "卡住了")):
            os.environ["FAKE_SCOUT"] = verdict
            task = ap.new_task("手写的任务", "", str(ws), None)
            with ap.board(self.p) as tasks:
                tasks.append(task)
            self.assertEqual(ap.tick(self.p), "ran:blocked", verdict)
            after = self.task(task["id"])
            self.assertEqual((after["repo"], after["last_result"]), (None, result), verdict)
            with ap.board(self.p) as tasks:
                tasks.clear()
        self.assertEqual((self.branches(ws / "alpha"), self.branches(ws / "beta"), self.branches(self.repo)), ("", "", ""))

    def test_a_workspace_todo_that_is_not_code_work_is_given_back(self):
        ws = self.workspace()
        os.environ["FAKE_SCOUT"] = "skip"
        todo = dict(self.todo("n1", title="回复 Cecilia"), repo=None, folder=str(ws))
        tid = self.intake([todo])["added"][0]["id"]
        self.assertEqual(ap.tick(self.p), "ran:declined")
        self.assertEqual(ap.load_tasks(self.p), [])
        entry = ap.load_intake(self.p)["n1"]
        self.assertEqual((entry["state"], entry["task"]), ("declined", tid))
        self.assertIn("飞书", entry["reason"])
        self.assertIn("## 选仓库", Path(entry["report"]).read_text())
        self.assertEqual((self.branches(ws / "alpha"), self.branches(ws / "beta")), ("", ""))
        self.assertEqual([n["id"] for n in self.notes()], ["mine"])

    def test_intake_needs_both_switches(self):
        ap.save_config(self.p, lambda c: c.update(auto_intake=False))
        self.assertEqual(self.intake([self.todo("n1")])["added"], [])
        self.assertIn('"auto_intake": true', self.cli("config", "--auto-intake", "on", check=True).stdout)
        ap.save_config(self.p, lambda c: c.update(enabled=False))
        self.assertEqual(self.intake([self.todo("n1")])["added"], [])
        self.assertEqual(ap.load_tasks(self.p), [])

    def test_a_todo_that_is_not_code_work_is_given_back(self):
        os.environ["FAKE_MODE"] = "skip"
        tid = self.intake([self.todo("n1", title="回复 Cecilia")])["added"][0]["id"]
        self.assertEqual(ap.tick(self.p), "ran:declined")
        self.assertIn("STATUS: skip", json.loads(self.log.read_text().splitlines()[-1])["prompt"])
        self.assertEqual(ap.load_tasks(self.p), [], "it leaves the board")
        entry = ap.load_intake(self.p)["n1"]
        self.assertEqual(entry["state"], "declined")
        self.assertIn("飞书", entry["reason"])
        self.assertTrue(Path(entry["report"]).exists())
        self.assertFalse((self.p.worktrees / tid).exists(), "the untouched copy is dropped")
        branches = subprocess.run(["git", "-C", str(self.repo), "branch", "--list", "dewdesk-auto/*"],
                                  capture_output=True, text=True).stdout
        self.assertEqual(branches.strip(), "")
        self.assertEqual([n["id"] for n in self.notes()], ["mine"], "giving a to-do back is not an alert")
        self.assertEqual(self.intake([self.todo("n1")])["added"], [])
        # A task the owner typed in is never dropped: there, skip only means blocked.
        mine = self.add()
        self.assertEqual(ap.tick(self.p), "ran:blocked")
        self.assertNotIn("STATUS: skip", json.loads(self.log.read_text().splitlines()[-1])["prompt"])
        self.assertEqual(self.task(mine)["status"], "blocked")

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
