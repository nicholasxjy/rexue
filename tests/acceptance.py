"""Exercise the registered Lua actions on a private Rex server with real Git."""

import base64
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
        for f in ("rexue.lua", "rexue_agents.lua", "examples/init.lua", "examples/rexue.toml", "tests/driver.lua"):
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
            if "--" in cmd:
                cmd.insert(cmd.index("--"), "--json")
            else:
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
        self.assertEqual({a["name"] for a in report["actions"]}, {"rexue_projects", "rexue_worktrees", "rexue_agents"})
        self.assertIn("rexue_agents", {p["name"] for p in report.get("plugins", [])})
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

    def agent_call(self, bid, method, args=None):
        cmd = ["block", "call", "-b", bid, method]
        if args is not None:
            cmd.append(json.dumps(args))
        out = self.rex(*cmd, raw=True)
        return json.loads(out) if out.strip() else {}

    def osc7501(self, state, kind=None, app=None, msg=None):
        pairs = [f"state={state}"]
        if kind:
            pairs.append(f"kind={kind}")
        if app:
            pairs.append(f"app={app}")
        if msg is not None:
            encoded = base64.b64encode(msg.encode("utf-8")).decode("ascii")
            pairs.append(f"msg={encoded}")
        return "\\033]7501;" + ":".join(pairs) + "\\033\\\\"

    def make_fake_cli(self, name, body, subdir="bin"):
        path = self.home / subdir / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/usr/bin/env python3\n" + body)
        path.chmod(0o755)
        return path

    def open_agent_pane(self, label, script_path, cwd=None, use_shell=False, argv0=None):
        target_cwd = cwd or self.main
        if use_shell:
            tab = self.rex("window", "new", label, "-s", self.sid, "-c", target_cwd,
                           "--shell=none", "--", "/bin/sh")
            bid = tab["block_ids"][0]
            cmd = f"exec -a {argv0} {script_path}" if argv0 else str(script_path)
            self.rex("send", "--submit", "-b", bid, cmd, raw=True)
            return tab["window_id"], bid
        tab = self.rex("window", "new", label, "-s", self.sid, "-c", target_cwd,
                       "--shell=none", "--", str(script_path))
        return tab["window_id"], tab["block_ids"][0]

    def wait_agents(self, panel_bid, predicate):
        last = None

        def check():
            nonlocal last
            last = self.agent_call(panel_bid, "refresh")
            return predicate(last)

        try:
            self.wait(check)
        except AssertionError:
            self.fail(f"Agents snapshot condition timed out; last={json.dumps(last)}")
        return last

    def server_warn_errors(self):
        self.log.flush()
        self.log.seek(0)
        lines = []
        for line in self.log.read().splitlines():
            if " WARN " in line or " ERROR " in line or "lua error" in line.lower():
                lines.append(line)
        return lines

    def test_agents_right_split_and_singleton_reuse(self):
        orig_win, orig_bid = self.focus()
        first = self.invoke(action="agents", bid=orig_bid)["created"]
        self.assertFalse(first["reused"])
        self.assertEqual(first["session_id"], self.sid)
        self.assertEqual(first["window_id"], orig_win)
        panel_bid = first["block_id"]
        # Right split keeps a single tab with two blocks.
        wins = self.snapshot()["windows"]
        self.assertEqual(len(wins), 1)
        self.assertEqual(len(wins[0]["layers"][0]["blocks"]), 2)
        self.assertEqual(self.focus(), (orig_win, panel_bid))

        # Reopening from a second tab reuses the exact same singleton block.
        tab2 = self.rex("window", "new", "tab2", "-s", self.sid, "-c", self.main)
        bid2 = tab2["block_ids"][0]
        reused = self.invoke(action="agents", bid=bid2)["created"]
        self.assertTrue(reused["reused"])
        self.assertEqual((reused["window_id"], reused["block_id"]), (orig_win, panel_bid))
        self.assertEqual(self.focus(), (orig_win, panel_bid))

        # Closing the panel allows fallback to new_window when no block_id is given.
        self.rex("block", "close", "-s", self.sid, panel_bid, raw=True)
        fallback = self.invoke(action="agents", no_block=True)["created"]
        self.assertFalse(fallback["reused"])
        self.assertNotEqual(fallback["window_id"], orig_win)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_detects_all_six_clis_and_rejects_spoofing(self):
        idle_body = (
            "import sys, time\n"
            "app = sys.argv[1] if len(sys.argv) > 1 else 'agent'\n"
            "sys.stdout.write(f'\\x1b]7501;state=idle:app={app}\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n"
        )
        # 1. pi running under node with argv0='pi' (via sh exec -a pi)
        pi_script = self.make_fake_cli("pi", idle_body)
        # Wait: ensure a real `node` process isn't required; exec -a pi sets argv0=pi on python3.
        # 2. agy, 3. codex, 4. claude (spawning foreground sleep child!), 5. opencode, 6. grok-<ver>
        agy_script = self.make_fake_cli("agy", idle_body)
        codex_script = self.make_fake_cli("codex", idle_body)
        opencode_script = self.make_fake_cli("opencode", idle_body)
        grok_script = self.make_fake_cli("grok-1.0.116-macos-aarch64", idle_body)
        # claude spawns a child `sleep 60` placed in the TTY foreground process group so
        # Rex reports foreground=sleep with ancestors=[python3(script=.../claude)].
        claude_script = self.make_fake_cli("claude",
            "import os, signal, subprocess, sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code:msg=UnVubmluZyBzbGVlcA==\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "signal.signal(signal.SIGTTOU, signal.SIG_IGN)\n"
            "p = subprocess.Popen(['sleep', '60'], preexec_fn=os.setpgrp)\n"
            "try:\n"
            "    os.tcsetpgrp(0, p.pid)\n"
            "except OSError:\n"
            "    pass\n"
            "try:\n"
            "    p.wait()\n"
            "finally:\n"
            "    try:\n"
            "        os.tcsetpgrp(0, os.getpgrp())\n"
            "    except OSError:\n"
            "        pass\n"
        )

        panel = self.invoke(action="agents")["created"]
        pbid = panel["block_id"]

        self.open_agent_pane("pi-tab", pi_script, use_shell=True, argv0="pi")
        self.open_agent_pane("agy-tab", agy_script)
        self.open_agent_pane("codex-tab", codex_script)
        self.open_agent_pane("claude-tab", claude_script)
        self.open_agent_pane("oc-tab", opencode_script)
        self.open_agent_pane("grok-tab", grok_script)

        # Spoofed OSC 7501 inside a plain shell MUST be ignored.
        spoof_tab = self.rex("window", "new", "plain-spoof", "-s", self.sid, "-c", self.main,
                             "--shell=none", "--", "/bin/sh")
        spoof_bid = spoof_tab["block_ids"][0]
        spoof = self.osc7501("blocked", kind="permission", app="claude-code", msg="SPOOFED")
        self.rex("send", "--submit", "-b", spoof_bid, f"printf '{spoof}'", raw=True)

        snap = self.wait_agents(pbid, lambda s: len(s["items"]) == 6)
        found = {it["agent"]: it for it in snap["items"]}
        self.assertEqual(set(found.keys()), {"pi", "agy", "codex", "claude", "opencode", "grok"})
        # claude stays detected while `sleep 60` runs as its child subprocess!
        self.assertEqual(found["claude"]["state"], "working")
        self.assertEqual(found["claude"]["msg"], "Running sleep")
        self.assertEqual(found["claude"]["source"], "L1")
        # Spoofed plain shell never appears.
        self.assertNotIn(spoof_bid, {it["block_id"] for it in snap["items"]})
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_urgency_sort_and_l3_fallback(self):
        def emitter(state, msg=None, kind=None, app="claude-code"):
            pairs = [f"state={state}", f"app={app}"]
            if kind:
                pairs.append(f"kind={kind}")
            if msg is not None:
                pairs.append("msg=" + base64.b64encode(msg.encode()).decode())
            seq = "\\x1b]7501;" + ":".join(pairs) + "\\x1b\\\\"
            return f"import sys, time\nsys.stdout.write('{seq}')\nsys.stdout.flush()\ntime.sleep(60)\n"

        s_blk = self.make_fake_cli("claude", emitter("blocked", "Allow bash?", "permission", "claude-code"), "b1")
        s_err = self.make_fake_cli("agy", emitter("error", "API timeout", None, "antigravity"), "b2")
        s_wrk = self.make_fake_cli("pi", emitter("working", "Editing file", None, "pi"), "b3")
        s_don = self.make_fake_cli("grok", emitter("done", "Finished task", None, "grok"), "b4")
        # Empty L1 + permission prompt text -> conservative L3 fallback.
        s_l3 = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('Do you want to allow this command?\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "b5")
        # Non-empty L1 idle + permission prompt text -> L1 MUST win over L3!
        s_l1_wins = self.make_fake_cli("opencode",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=idle:app=opencode\\x1b\\\\')\n"
            "sys.stdout.write('Do you want to allow this command?\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "b6")

        panel = self.invoke(action="agents")["created"]
        pbid = panel["block_id"]
        _, bid_blk = self.open_agent_pane("blk", s_blk)
        _, bid_err = self.open_agent_pane("err", s_err)
        _, bid_wrk = self.open_agent_pane("wrk", s_wrk)
        _, bid_don = self.open_agent_pane("don", s_don)
        _, bid_l3 = self.open_agent_pane("l3", s_l3)
        _, bid_l1w = self.open_agent_pane("l1w", s_l1_wins)

        l1_ids = (bid_blk, bid_err, bid_wrk, bid_don, bid_l1w)
        snap = self.wait_agents(pbid, lambda s: (
            len(s["items"]) == 6
            and all(it["source"] == "L1" for it in s["items"] if it["block_id"] in l1_ids)
        ))
        by_id = {it["block_id"]: it for it in snap["items"]}
        self.assertEqual(by_id[bid_l3]["source"], "L3")
        self.assertEqual((by_id[bid_l3]["state"], by_id[bid_l3]["kind"]), ("blocked", "permission"))
        self.assertEqual(by_id[bid_l1w]["source"], "L1")
        self.assertEqual(by_id[bid_l1w]["state"], "idle")

        # Verify flat urgency order: blocked (ties by updated_at desc, block_id asc) > error > working > done > idle
        order = [it["state"] for it in snap["items"]]
        self.assertEqual(order, ["blocked", "blocked", "error", "working", "done", "idle"])
        self.assertEqual(snap["items"][2]["block_id"], bid_err)
        self.assertEqual(snap["items"][3]["block_id"], bid_wrk)
        self.assertEqual(snap["items"][4]["block_id"], bid_don)
        self.assertEqual(snap["items"][5]["block_id"], bid_l1w)
        self.assertEqual(snap["counts"]["needs_action"], 3)
        self.assertEqual(snap["counts"]["working"], 1)
        self.assertEqual(snap["counts"]["idle"], 1)
        self.assertEqual(snap["counts"]["unread"], 1)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_lifecycle_unread_done_and_exited_error(self):
        panel = self.invoke(action="agents")["created"]
        pbid = panel["block_id"]

        # 1. done stays unread until jumped to or dismissed.
        s_done = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=done:app=pi:msg=RG9uZSE=\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "lc1")
        _, bid_done = self.open_agent_pane("done-tab", s_done)
        snap = self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_done and it["unread"] for it in s["items"]))
        self.assertEqual(self.agent_call(pbid, "jump", {"block_id": bid_done})["ok"], True)
        snap = self.agent_call(pbid, "refresh")
        done_row = next(it for it in snap["items"] if it["block_id"] == bid_done)
        self.assertEqual(done_row["state"], "done")
        self.assertFalse(done_row["unread"])

        # 2. Normal exit (returns to sh with code 0) auto-removes.
        s_ok = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=codex\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(1.5)\n", "lc2")
        # Run without exec so /bin/sh stays alive after the agent exits.
        tab_ok = self.rex("window", "new", "ok-sh", "-s", self.sid, "-c", self.main,
                          "--shell=none", "--", "/bin/sh")
        bid_ok2 = tab_ok["block_ids"][0]
        self.rex("send", "--submit", "-b", bid_ok2, str(s_ok), raw=True)
        self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_ok2 for it in s["items"]))
        self.wait_agents(pbid, lambda s: all(it["block_id"] != bid_ok2 for it in s["items"]))

        # 3. Error exit stays visible as dismissible error entry until cleared with dismiss/x.
        s_err = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=error:app=claude-code:msg=Q3Jhc2hlZA==\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(1.2)\n"
            "sys.exit(2)\n", "lc3")
        tab_err = self.rex("window", "new", "err-sh", "-s", self.sid, "-c", self.main,
                           "--shell=none", "--", "/bin/sh")
        bid_err = tab_err["block_ids"][0]
        self.rex("send", "--submit", "-b", bid_err, str(s_err), raw=True)
        self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_err and it["state"] == "error" for it in s["items"]))
        snap = self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_err and it["exited"] for it in s["items"]))
        err_row = next(it for it in snap["items"] if it["block_id"] == bid_err)
        self.assertEqual(err_row["state"], "error")
        self.assertTrue(err_row["exited"])

        # Cannot dismiss active done row (only unread or exited error); can dismiss exited error.
        bad = self.agent_call(pbid, "dismiss", {"block_id": bid_done})
        self.assertFalse(bad["ok"])
        self.assertEqual(bad["reason"], "not_dismissible")
        good = self.agent_call(pbid, "dismiss", {"block_id": bid_err})
        self.assertTrue(good["ok"])
        snap = self.agent_call(pbid, "refresh")
        self.assertNotIn(bid_err, {it["block_id"] for it in snap["items"]})
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_layout_drawer_jump_and_teardown(self):
        panel = self.invoke(action="agents")["created"]
        pbid = panel["block_id"]

        s_blk = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QWxsb3cgZ2l0IHN0YXR1cz8=\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "ui1")
        wid_t, bid_t = self.open_agent_pane("agent-tab", s_blk)
        self.rex("window", "rename", wid_t, "renamed-agent", raw=True)
        self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_t and it["window_label"] == "renamed-agent" for it in s["items"]))

        # Narrow split (<60 cols): single-line layout.
        self.agent_call(pbid, "resize", {"columns": 45, "rows": 18})
        snap_n = self.agent_call(pbid, "refresh")
        self.assertEqual(snap_n["mode"], "narrow")
        cap_n = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("Agents", cap_n)
        self.assertIn("claude", cap_n)

        # Wide layout (>=60 cols): two-line Swarm-Board rows + detail drawer.
        self.agent_call(pbid, "resize", {"columns": 120, "rows": 24})
        snap_w = self.agent_call(pbid, "refresh")
        self.assertEqual(snap_w["mode"], "wide")
        cap_w = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("permission", cap_w)
        self.assertIn("Allow git status?", cap_w)
        self.assertIn("L1", cap_w)

        det = self.agent_call(pbid, "toggle_detail")
        self.assertTrue(det["detail_open"])
        cap_d = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn(bid_t, cap_d)

        # Jump switches to renamed tab while keeping the Agents panel alive.
        jmp = self.agent_call(pbid, "jump", {"block_id": bid_t})
        self.assertTrue(jmp["ok"])
        self.assertEqual(jmp["window_id"], wid_t)
        self.assertEqual(self.focus(), (wid_t, bid_t))

        # Wait past one 2s fallback tick to verify timer is live, then test vanished pane jump.
        time.sleep(2.2)
        snap_tick = self.agent_call(pbid, "snapshot")
        self.assertGreaterEqual(snap_tick["stats"]["ticks"], 1)
        self.rex("window", "close", "-s", self.sid, wid_t, raw=True)
        gone = self.agent_call(pbid, "jump", {"block_id": bid_t})
        self.assertFalse(gone["ok"])
        self.assertEqual(gone["reason"], "pane_closed")

        # Clean close cancels timers without server warnings/errors.
        self.rex("block", "close", "-s", self.sid, pbid, raw=True)
        time.sleep(2.2)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_bee_sprites_vt_and_animation(self):
        panel = self.invoke(action="agents")["created"]
        pbid = panel["block_id"]
        self.agent_call(pbid, "resize", {"columns": 120, "rows": 20})

        # Empty state: resting bee shown, animation timer idle.
        snap_empty = self.wait_agents(pbid, lambda s: s["counts"]["total"] == 0)
        self.assertFalse(snap_empty["animating"])
        self.assertEqual(snap_empty["anim_frame"], 0)
        cap_empty = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("No running agents in this session", cap_empty)
        self.assertTrue(any(ch in cap_empty for ch in ("▀", "▄", "█")))

        def emitter(state, msg=None, kind=None, app="agent"):
            pairs = [f"state={state}", f"app={app}"]
            if kind:
                pairs.append(f"kind={kind}")
            if msg is not None:
                pairs.append("msg=" + base64.b64encode(msg.encode()).decode())
            seq = "\\x1b]7501;" + ":".join(pairs) + "\\x1b\\\\"
            return f"import sys, time\nsys.stdout.write('{seq}')\nsys.stdout.flush()\ntime.sleep(60)\n"

        # Idle + done only -> no animation timer running.
        wid_idl, _ = self.open_agent_pane("idl", self.make_fake_cli("opencode", emitter("idle", app="opencode"), "bee1"))
        wid_don, _ = self.open_agent_pane("don", self.make_fake_cli("pi", emitter("done", "All done", app="pi"), "bee2"))
        snap_rest = self.wait_agents(pbid, lambda s: len(s["items"]) == 2 and all(it["source"] == "L1" for it in s["items"]))
        self.assertFalse(snap_rest["animating"])
        self.assertEqual(snap_rest["anim_frame"], 0)
        time.sleep(0.75)
        self.assertFalse(self.agent_call(pbid, "snapshot")["animating"])
        self.assertEqual(self.agent_call(pbid, "snapshot")["anim_frame"], 0)

        # Add blocked, error, working -> animation starts and all 5 poses are distinct.
        wid_blk, _ = self.open_agent_pane("blk", self.make_fake_cli("claude", emitter("blocked", "Allow bash?", "permission", "claude-code"), "bee3"))
        wid_err, _ = self.open_agent_pane("err", self.make_fake_cli("agy", emitter("error", "Boom", app="antigravity"), "bee4"))
        wid_wrk, _ = self.open_agent_pane("wrk", self.make_fake_cli("codex", emitter("working", "Running", app="codex"), "bee5"))
        snap_all = self.wait_agents(pbid, lambda s: len(s["items"]) == 5 and all(it["source"] == "L1" for it in s["items"]))
        self.assertTrue(snap_all["animating"])
        frames = {snap_all["anim_frame"]}
        self.wait(lambda: (frames.add(self.agent_call(pbid, "snapshot")["anim_frame"]) or len(frames) >= 2))
        self.assertEqual(frames, {0, 1})

        # Wide (120x20): half-block bees + truecolor VT + pill bg preserved + 5 distinct poses.
        cap_w = self.rex("capture", "-b", pbid, "--trim", raw=True)
        vt_w = self.agent_call(pbid, "format", {"format": "vt"})["content"]
        self.assertIn("38;2;", vt_w)
        self.assertIn("48;2;", vt_w)
        # Selected row is blocked (top item); permission pill keeps its dark/light bg.
        self.assertTrue("48;2;69;26;3" in vt_w or "48;2;254;243;199" in vt_w)
        w_lines = cap_w.splitlines()
        poses = {}
        for st in ("blocked", "error", "working", "done", "idle"):
            idx = next(i for i, ln in enumerate(w_lines) if i > 0 and f" {st} " in ln)
            poses[st] = (w_lines[idx][:6], w_lines[idx + 1][:6] if idx + 1 < len(w_lines) else "")
            self.assertTrue(any(ch in poses[st][0] + poses[st][1] for ch in ("▀", "▄", "█")), f"missing bee for {st}")
        self.assertEqual(len(set(poses.values())), 5, f"expected 5 distinct bee poses: {poses}")

        # Narrow (45x18): compact 3-col mini-bees + truecolor VT.
        self.agent_call(pbid, "resize", {"columns": 45, "rows": 18})
        self.agent_call(pbid, "refresh")
        cap_n = self.rex("capture", "-b", pbid, "--trim", raw=True)
        vt_n = self.agent_call(pbid, "format", {"format": "vt"})["content"]
        self.assertTrue(any(ch in cap_n for ch in ("▀", "▄", "█")))
        self.assertIn("38;2;", vt_n)
        self.assertIn("48;2;", vt_n)

        # Removing working & blocked stops animation automatically.
        self.rex("window", "close", "-s", self.sid, wid_blk, raw=True)
        self.rex("window", "close", "-s", self.sid, wid_wrk, raw=True)
        snap_stopped = self.wait_agents(pbid, lambda s: not s["animating"] and s["anim_frame"] == 0)
        self.assertFalse(snap_stopped["animating"])
        time.sleep(0.75)
        self.assertFalse(self.agent_call(pbid, "snapshot")["animating"])
        self.assertEqual(self.agent_call(pbid, "snapshot")["anim_frame"], 0)

        # Clean close cancels all timers without server warnings/errors.
        self.rex("block", "close", "-s", self.sid, pbid, raw=True)
        time.sleep(0.8)
        self.assertEqual(self.server_warn_errors(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
