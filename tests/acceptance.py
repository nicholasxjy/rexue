"""Exercise the registered Lua actions on a private Rex server with real Git."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class Rexue(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = home = Path(tmp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "GIT_", "XDG_"))}
        self.env.update(HOME=str(home), LC_ALL="C", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        self.endpoint = "unix://" + str(home / "test.sock")
        for f in ("rexue.lua", "examples/init.lua", "examples/rexue.toml", "tests/driver.lua"):
            shutil.copy(ROOT / f, home)
        self.settings = home / "rexue.toml"
        self.log = (home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = subprocess.Popen([
            "rex", "server", "run", "--listen", self.endpoint, "--restore=false",
            "--config", home / "driver.lua", "--state-dir", home / "state",
        ], env=self.env, stdout=self.log, stderr=self.log)
        self.addCleanup(self.stop)
        self.wait(lambda: (home / "test.sock").exists())
        self.assertEqual(self.rex("whoami")["pid"], self.server.pid)
        self.main = self.repo("projects/app")
        self.bucket = home / ".rex/worktrees/app"
        self.sid = self.rex("new", "fixture", "-c", self.main)["session_id"]
        self.bid = self.focus()[1]
        self.ready(self.bid, self.main)

    def stop(self):
        if self.server.poll() is None:
            self.server.terminate()
        self.server.wait(timeout=5)

    def wait(self, condition):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(0.05)
        self.log.seek(0)
        self.fail("Timed out waiting for Rex\n" + self.log.read()[-1200:])

    def rex(self, *args, failure=None, raw=False):
        cmd = ["rex", "-S", self.endpoint, "--autostart=false", *args]
        if not raw:
            cmd.append("--json")
        p = subprocess.run(cmd, capture_output=True, env=self.env, text=True, timeout=15)
        if failure:
            self.assertNotEqual(p.returncode, 0, p.stdout)
            self.assertIn(failure, p.stderr)
            return p.stderr
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout) if not raw else p.stdout

    def git(self, *args, cwd=None):
        return subprocess.check_output(["git", "-C", cwd or self.main, *args], env=self.env, text=True).strip()

    def repo(self, name):
        path = self.home / name
        path.mkdir(parents=True)
        self.git("init", "-q", "-b", "main", cwd=path)
        (path / "tracked").write_text("fixture")
        self.git("add", "tracked", cwd=path)
        self.commit(path)
        return path

    def commit(self, path):
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-qm", "fixture", cwd=path)

    def invoke(self, *answers, action="worktrees", bid=None, failure=None, **options):
        payload = json.dumps(dict(action=action, answers=answers, **options), default=str)
        return self.rex("do", "test_rexue", "-s", self.sid, "-b", bid or self.bid, "--args", payload, failure=failure)

    def snapshot(self, sid=None):
        return self.rex("session", "inspect", sid or self.sid)

    def focus(self, sid=None):
        s = self.snapshot(sid)
        w = next(w for w in s["windows"] if w["window_id"] == s["active_window_id"])
        return w["window_id"], w["focused_block_id"]

    def ready(self, bid, path):
        # Login scripts can briefly change the foreground process after the shell
        # first reports a cwd. Wait until this private terminal executes input.
        marker = str(time.monotonic_ns())
        self.rex("send", "--submit", "-b", bid, "printf 'rexue-ready-%s\\n' " + marker, raw=True)
        self.wait(lambda: "rexue-ready-" + marker in self.rex("capture", "-b", bid, "--trim", raw=True))

        def cwd():
            p = json.loads(self.rex("block", "call", "-b", bid, "process", raw=True))
            return (p.get("foreground") or {}).get("cwd") == str(path)
        self.wait(cwd)

    def create(self, name, bid=None):
        result = self.invoke("new", name, bid=bid)
        tab = result["created"]
        self.assertEqual((result["selected"], result["window"]), (self.sid, tab["window_id"]))
        self.assertEqual(self.focus(), (tab["window_id"], tab["block_ids"][0]))
        self.ready(tab["block_ids"][0], self.bucket / name)
        return tab["block_ids"][0]

    def test_projects(self):
        special = self.repo(".config/配置 $x ' (1)")
        self.repo("projects/archive/hidden")
        (self.main / "sub").mkdir()
        (self.home / "projects/alias").symlink_to(self.main)
        (self.home / "projects/invalid/.git").mkdir(parents=True)
        self.settings.write_text('projects = [\n "~/.config", "~/projects", "~/missing", "~/projects/app", "~/projects",\n]\n')
        before = self.rex("ls")["sessions"]
        p = self.invoke(action="projects")["prompts"][0]
        self.assertEqual({item["id"] for item in p["items"]}, {str(special), str(self.main)})
        self.assertEqual(len(p["items"]), 2)
        self.assertEqual(p["items"][0]["title"], ".config/" + special.name)
        self.assertEqual(len(self.rex("ls")["sessions"]), len(before))
        for _ in range(2):
            result = self.invoke(special, action="projects")
            sid = result["created"]["session_id"]
            self.assertEqual(result["selected"], sid)
            self.assertEqual(self.snapshot(sid)["label"], ".config/" + special.name)
            self.ready(self.focus(sid)[1], special)
        self.assertEqual(len(self.rex("ls")["sessions"]), len(before) + 2)

    def test_installation_and_configuration(self):
        report = json.loads(subprocess.check_output(
            ["rex", "config", "check", self.home / "init.lua", "--json"], env=self.env))
        self.assertFalse(report.get("diagnostics"))
        self.assertEqual({a["name"] for a in report["actions"]}, {"rexue_projects", "rexue_worktrees"})
        self.settings.write_text('projects = []')
        self.invoke(action="projects", failure="No Git projects")
        self.settings.write_text('projects = ["not-absolute"]')
        self.invoke(action="projects", failure="absolute path")
        self.settings.write_text('projects = ["~/projects"]\nother = true')
        self.invoke(action="projects", failure="Expected projects")

    def test_lifecycle(self):
        orig = self.focus()
        name = "开发$test"
        path = self.bucket / name
        bid = self.create(name)
        self.assertIn("worktree " + str(path), self.git("worktree", "list", "--porcelain"))
        self.assertEqual(len(self.snapshot()["windows"]), 2)
        self.assertEqual(len(self.rex("ls")["sessions"]), 1)
        self.rex("window", "rename", self.focus()[0], "renamed", raw=True)
        selected = self.invoke(self.main, bid=bid)
        self.assertEqual((selected["selected"], selected["window"]), (self.sid, orig[0]))
        self.assertEqual(self.focus(), orig)
        self.invoke(path)
        self.assertEqual(self.focus()[1], bid)
        self.assertEqual(len(self.snapshot()["windows"]), 2)
        cancelled = self.invoke("delete", path, "cancel")
        self.assertEqual(len(cancelled["prompts"]), 3)
        self.assertTrue(path.exists())
        result = self.invoke("delete", path, "back", path, "delete", bid=bid)
        self.assertEqual(result["prompts"][-1]["title"], "Worktree deleted")
        self.assertFalse(path.exists())
        self.assertNotIn(str(path), self.git("worktree", "list", "--porcelain"))
        self.git("show-ref", "--verify", "refs/heads/" + name)
        self.assertEqual(self.focus(), orig)
        self.assertEqual(len(self.snapshot()["windows"]), 1)

    def test_back_from_new_and_empty_delete(self):
        before = self.focus()
        for back in ("back", False):
            prompts = self.invoke("new", back, "delete", back)["prompts"]
            self.assertEqual([p["title"] for p in prompts], [
                "Worktrees · app", "New Worktree", "Worktrees · app", "Delete Worktree", "Worktrees · app",
            ])
            self.assertTrue(prompts[1]["allow_other"])
            for step in (1, 3):
                self.assertEqual(prompts[step]["items"][0]["title"], "← Back to Worktrees")
            self.assertEqual(self.focus(), before)
            self.assertEqual(len(self.snapshot()["windows"]), 1)
            self.assertFalse(self.bucket.exists())
            self.assertEqual(self.git("branch", "--format=%(refname:short)"), "main")

        # A typed name is a different response from selecting the Back row.
        result = self.invoke("new", "back", "new", {"text": "back"})
        self.ready(result["created"]["block_ids"][0], self.bucket / "back")
        self.assertEqual(len(self.snapshot()["windows"]), 2)

    def test_back_from_confirmation_refreshes_targets(self):
        path = self.bucket / "topic"
        bid = self.create("topic")
        for back in ("back", False):
            prompts = self.invoke("delete", path, back, back)["prompts"]
            self.assertEqual([p["title"] for p in prompts], [
                "Worktrees · app", "Delete Worktree", "Delete topic?", "Delete Worktree", "Worktrees · app",
            ])
            self.assertEqual(prompts[2]["items"][0]["title"], "← Back to Delete Worktree")
            self.assertTrue(path.is_dir())
            self.assertEqual(self.focus()[1], bid)
        prompts = self.invoke("delete", path, "back", "back", change="lock", change_at=3,
                              main=self.main, path=path)["prompts"]
        self.assertEqual([row["id"] for row in prompts[3]["items"]], ["back"])
        self.assertTrue(path.is_dir())
        self.assertEqual(self.focus()[1], bid)

    def test_nested_checkout_and_collisions(self):
        self.repo(".config/app")
        self.bucket = self.bucket.with_name("projects-app")
        inner = self.main / "subdir"
        inner.mkdir()
        b = self.rex("window", "new", "nested", "-s", self.sid, "-c", inner)["block_ids"][0]
        self.ready(b, inner)
        bid = self.create("first", b)
        path = self.bucket / "first"
        self.commit(path)
        subdir = path / "subdir"
        subdir.mkdir()
        self.rex("send", "--submit", "-b", bid, "cd subdir", raw=True)
        self.ready(bid, subdir)
        self.create("second", bid)
        self.assertEqual(self.git("rev-parse", "first"), self.git("rev-parse", "second"))
        self.assertNotEqual(self.git("rev-parse", "main"), self.git("rev-parse", "second"))
        self.invoke(path)
        self.assertEqual(self.focus()[1], bid)

    def test_deletion_guards(self):
        path = self.bucket / "work"
        bid = self.create("work")
        external = self.home / "external"
        self.git("worktree", "add", "-q", "--detach", external)
        items = self.invoke("delete")["prompts"][1]["items"]
        self.assertEqual([x["id"] for x in items], [str(path), "back"])
        self.assertIn(str(external), [x["id"] for x in self.invoke()["prompts"][0]["items"]])
        for filename in ("untracked", "tracked"):
            (path / filename).write_text("must survive")
            self.invoke("delete", path, "delete", failure="modified or untracked")
            self.assertEqual((path / filename).read_text(), "must survive")
            self.assertEqual(self.focus()[1], bid)
            if filename == "untracked":
                (path / filename).unlink()
            else:
                self.git("restore", "tracked", cwd=path)
        self.invoke("delete", path, "delete", change="lock", change_at=3, path=path, main=self.main, failure="Checkout changed")
        empty = self.invoke("delete", "back")["prompts"][1]["items"]
        self.assertEqual([item["id"] for item in empty], ["back"])
        self.assertIn("No unlocked", empty[0]["subtitle"])
        self.git("worktree", "unlock", path)
        extra = self.rex("window", "new", "work", "-s", self.sid, "-c", path)["block_ids"][0]
        self.ready(extra, path)
        self.invoke("delete", path, failure="Multiple tabs")
        self.assertTrue(path.exists() and external.exists())
        self.assertEqual(len(self.snapshot()["windows"]), 3)

    def test_input_and_partial_failure(self):
        self.invoke("new")
        for name in ("../escape", "-option", "a/b", "", "a b", ".."):
            self.invoke("new", name, failure="name")
        self.assertFalse(self.bucket.exists())
        self.invoke("new", "work", fail="open", failure="Worktree created")
        path = self.bucket / "work"
        self.assertTrue(path.is_dir())
        self.invoke("new", "work", failure="already exists")
        self.invoke(path)
        self.ready(self.focus()[1], path)
        self.invoke("delete", path, "delete", fail="close", failure="Worktree deleted. Check the tab manually")
        self.assertFalse(path.exists())
        self.assertEqual(len(self.snapshot()["windows"]), 2)

    def test_stale_tab_and_unrelated_directory(self):
        path = self.bucket / "work"
        bid = self.create("work")
        self.invoke("delete", path, "delete", change="close", change_at=3,
                    window=self.focus()[0], failure="Tabs changed")
        self.assertTrue(path.is_dir())
        self.invoke(path)
        moved = self.focus()[1]
        self.assertNotEqual(bid, moved)
        self.ready(moved, path)
        self.rex("send", "--submit", "-b", moved, "cd /", raw=True)
        self.ready(moved, Path("/"))
        self.invoke("delete", path, "delete")
        self.assertFalse(path.exists())
        self.assertEqual(self.focus()[1], moved)
        self.assertEqual(len(self.snapshot()["windows"]), 2)

    def test_other_session_is_protected(self):
        path = self.bucket / "shared"
        self.git("worktree", "add", "-q", "-b", "shared", path)
        session = self.rex("new", "other", "-c", path)["session_id"]
        self.ready(self.focus(session)[1], path)
        self.invoke("delete", path, failure="another session")
        self.invoke(path)
        self.ready(self.focus()[1], path)
        self.invoke("delete", path, failure="Multiple tabs")
        self.assertTrue(path.exists())
        self.assertEqual(len(self.snapshot(session)["windows"]), 1)

    def test_partial_creation_and_recovery(self):
        hook = self.main / ".git/hooks/post-checkout"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        self.invoke("new", "partial", failure="Worktree registered")
        self.assertEqual(len(self.snapshot()["windows"]), 1)
        path = self.bucket / "partial"
        self.invoke(path, fail="select", failure="Select it manually")
        self.ready(self.focus()[1], path)
        self.invoke(path)
        self.assertEqual(len(self.snapshot()["windows"]), 2)

    def test_splits_and_last_window(self):
        original = self.focus()[0]
        path = self.bucket / "protected"
        bid = self.create("protected")
        split = self.rex("split", "-s", self.sid, "-b", bid, "--split=right", "-c", self.main)
        other = split["block_ids"][0]
        self.ready(other, self.main)
        self.invoke("delete", path, failure="extra panes")
        self.rex("block", "close", "-s", self.sid, other, raw=True)
        self.rex("window", "close", "-s", self.sid, original, raw=True)
        self.invoke("delete", path, bid=bid, failure="another tab")
        self.assertTrue(path.exists())
        self.assertEqual(self.focus()[1], bid)

    def test_timeout_after_creation(self):
        path = self.bucket / "delayed"
        self.invoke("new", "delayed", fail="timeout", failure="Tab creation unconfirmed")
        window, bid = self.focus()
        self.ready(bid, path)
        self.assertEqual(self.invoke(path)["window"], window)
        self.assertEqual(len(self.snapshot()["windows"]), 2)
        self.assertEqual(self.git("worktree", "list", "--porcelain").count("worktree "), 2)

    def test_symlink_escape(self):
        outside = self.home / "outside"
        outside.mkdir()
        (self.home / ".rex").symlink_to(outside)
        self.invoke("new", "escape", failure="Unsafe directory")
        self.assertEqual(list(outside.iterdir()), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
