"""Isolated acceptance suite for Rexue Studio (real Git + private Rex server)."""

import base64
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import time
import unicodedata
import unittest

ROOT = Path(__file__).resolve().parents[1]

RGB_RE = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
LIGHT_ANSI_RE = re.compile(r"\x1b\[[0-9;]*38;5;[1-6]m")
DARK_ANSI_RE = re.compile(r"\x1b\[[0-9;]*38;5;(?:9|10|11|12|13|14)m")
STRIKE_RE = re.compile(r"\x1b\[(?:[0-9;]*;)?9(?:;|m)")
ANSI_STRIP_RE = re.compile(r"\x1b\[[0-9;]*m")


def cell_width(s):
    w = 0
    for ch in s:
        if unicodedata.combining(ch):
            continue
        w += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
    return w


def find_node(node, bid):
    if not node or not bid:
        return None
    if node.get("block_id") == bid:
        return node
    sp = node.get("split")
    if sp:
        return find_node(sp.get("before"), bid) or find_node(sp.get("after"), bid)
    return None


def has_block(node, bid):
    return find_node(node, bid) is not None


def find_split_between(node, a, b):
    if not node or not node.get("split"):
        return None
    sp = node["split"]
    if has_block(sp.get("before"), a) and has_block(sp.get("after"), b):
        return sp
    return find_split_between(sp.get("before"), a, b) or find_split_between(sp.get("after"), a, b)


def osc7501(state, app="pi", msg=None, kind=None):
    pairs = [f"state={state}", f"app={app}"]
    if kind:
        pairs.append(f"kind={kind}")
    if msg is not None:
        pairs.append("msg=" + base64.b64encode(msg.encode("utf-8")).decode("ascii"))
    return "\\x1b]7501;" + ":".join(pairs) + "\\x1b\\\\"


class RexueStudioBase(unittest.TestCase):
    server_args = ()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = home = Path(tmp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "GIT_", "XDG_"))}
        self.env.update(
            HOME=str(home),
            LC_ALL="C.UTF-8",
            LANG="C.UTF-8",
            GIT_CONFIG_NOSYSTEM="1",
            GIT_CONFIG_GLOBAL=os.devnull,
        )
        self.endpoint = "unix://" + str(home / "test.sock")

        for f in (
            "rexue.lua",
            "rexue_studio_theme.lua",
            "rexue_diff.lua",
            "rexue_diff_git.lua",
            "rexue_diff_syntax.lua",
            "rexue_diff_sbs.lua",
            "examples/init.lua",
            "examples/rexue.toml",
            "tests/driver.lua",
        ):
            shutil.copy(ROOT / f, home)
        for pattern in ("rexue_agents*.lua", "rexue_notes*.lua", "rexue_tasks*.lua"):
            for module in ROOT.glob(pattern):
                shutil.copy(module, home)
        if self._testMethodName == "test_studio_agents_cockpit_live_behaviors_and_drawers":
            steps_copy = home / "rexue_agents_steps.lua"
            src = steps_copy.read_text(encoding="utf-8")
            src = src.replace("M.STALL_FROZEN_SEC = 30", "M.STALL_FROZEN_SEC = 2", 1)
            steps_copy.write_text(src, encoding="utf-8")

        self.settings = home / "rexue.toml"
        self.log = (home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = subprocess.Popen(
            [
                "rex", "server", "run",
                "--listen", self.endpoint,
                "--restore=false",
                "--config", home / "driver.lua",
                "--state-dir", home / "state",
                *self.server_args,
            ],
            env=self.env,
            stdout=self.log,
            stderr=self.log,
        )
        self.addCleanup(self.stop)
        self.wait(lambda: (home / "test.sock").exists())
        self.assertEqual(self.rex("whoami")["pid"], self.server.pid)
        for flavor in ("rexue.agents.view", "com.rexue.tasks.view", "com.rexue.diff.view", "com.rexue.notes.view"):
            self.wait_for_plugin(flavor)

        self.main = self.repo("projects/studio-app")
        self.sid = self.rex("new", "studio-sess", "-c", str(self.main))["session_id"]
        self.bid = self.focus()[1]
        self.ready(self.bid, self.main)

    def stop(self):
        if self.server.poll() is None:
            self.server.terminate()
        self.server.wait(timeout=5)

    def wait(self, condition, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(0.05)
        self.log.seek(0)
        self.fail("Timed out waiting for condition\n" + self.log.read()[-1600:])

    def rex(self, *args, failure=None, raw=False):
        cmd = ["rex", "-S", self.endpoint, "--autostart=false", *args]
        is_api = len(args) >= 2 and args[0] == "api" and args[1] == "call"
        if not raw and not is_api:
            if "--" in cmd:
                cmd.insert(cmd.index("--"), "--json")
            else:
                cmd.append("--json")
        p = subprocess.run(cmd, capture_output=True, env=self.env, text=True, timeout=20)
        if failure:
            self.assertNotEqual(p.returncode, 0, p.stdout)
            self.assertIn(failure, p.stderr)
            return p.stderr
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout if raw else json.loads(p.stdout)

    def wait_for_plugin(self, flavor):
        def registered():
            p = subprocess.run(
                ["rex", "-S", self.endpoint, "--autostart=false", "block", "types", "--json"],
                capture_output=True, env=self.env, text=True, timeout=15,
            )
            if p.returncode != 0:
                return False
            data = json.loads(p.stdout)
            return any(
                f.get("flavor") == flavor
                for c in data.get("creators") or []
                for f in c.get("flavors") or []
            )
        self.wait(registered, timeout=10)

    def git(self, *args, cwd=None):
        return subprocess.check_output(["git", "-C", str(cwd or self.main), *args], env=self.env, text=True).strip()

    def repo(self, name):
        path = self.home / name
        path.mkdir(parents=True, exist_ok=True)
        self.git("init", "-q", "-b", "main", cwd=path)
        (path / "README.md").write_text("# studio fixture\n", encoding="utf-8")
        self.git("add", "README.md", cwd=path)
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-q", "-m", "init", cwd=path)
        return path

    def snapshot(self, sid=None):
        return self.rex("session", "inspect", sid or self.sid)

    def focus(self, sid=None):
        snap = self.snapshot(sid)
        for w in snap["windows"]:
            if w["window_id"] == snap["active_window_id"]:
                return w["window_id"], w["focused_block_id"]
        self.fail(f"No active window in {snap}")

    def proc_info(self, bid, sid=None):
        return json.loads(self.rex("block", "call", "-s", sid or self.sid, "-b", bid, "process", raw=True))

    def ready(self, bid, path, sid=None):
        target = str(Path(path).resolve())

        def at():
            p = self.proc_info(bid, sid=sid)
            fg = p.get("foreground") or {}
            child = p.get("child") or {}
            for info in (fg, child):
                cwd = info.get("cwd")
                if cwd and str(Path(cwd).resolve()) == target:
                    return True
            return False

        self.wait(at, timeout=10)

    def resize_block(self, bid, cols, rows, sid=None):
        self.call(bid, "resize", {"columns": cols, "rows": rows}, sid=sid)

    def call(self, bid, method, args=None, sid=None):
        cmd = ["block", "call", "-s", sid or self.sid, "-b", bid, method]
        if args is not None:
            cmd.append(json.dumps(args))
        return json.loads(self.rex(*cmd, raw=True))

    def invoke_studio(self, bid=None, sid=None, failure=None, autobalance=False):
        payload = {"action": "studio", "answers": []}
        if autobalance:
            payload["autobalance"] = True
        args = [
            "do", "test_rexue",
            "-s", sid or self.sid,
            "-b", bid if bid is not None else self.bid,
            "--args", json.dumps(payload),
        ]
        return self.rex(*args, failure=failure)

    def open_tab(self, label, cwd=None, sid=None, command=None, focus=False):
        opts = {"cwd": str(cwd or self.main), "login": False}
        if command is not None:
            opts["shell"] = "none"
            opts["command"] = command
        req = {
            "session_id": sid or self.sid,
            "window_label": label,
            "focus": focus,
            "layout": {
                "block": {
                    "flavor": "com.superlogical.terminal.shell",
                    "label": label,
                    "options": opts,
                }
            },
        }
        res = self.rex("api", "call", "session.new_window", json.dumps(req))
        return res["window_id"], res["block_ids"][0]

    def make_fake_cli(self, name, body, subdir):
        d = self.home / "bin" / subdir
        d.mkdir(parents=True, exist_ok=True)
        path = d / name
        path.write_text("#!/usr/bin/env python3\n" + body, encoding="utf-8")
        path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        return str(path)

    def server_warn_errors(self):
        self.log.seek(0)
        lines = self.log.read().splitlines()
        return [ln for ln in lines if " WARN " in ln or " ERROR " in ln]

    def find_window(self, wid, sid=None):
        snap = self.snapshot(sid)
        for w in snap["windows"]:
            if w["window_id"] == wid:
                return w
        self.fail(f"Window {wid} not found")

    def tiled_blocks(self, wid, sid=None):
        w = self.find_window(wid, sid=sid)
        return w["layers"][0]["blocks"]

    def floating_layers(self, wid, sid=None):
        w = self.find_window(wid, sid=sid)
        return [layer for layer in w["layers"] if layer["kind"] == "floating"]

    def keys(self, bid, *ks, sid=None):
        self.rex("send-key", "-s", sid or self.sid, "-b", bid, *ks, raw=True)

    def send_text(self, bid, text, sid=None):
        self.rex("send", "-s", sid or self.sid, "-b", bid, text, raw=True)

    def paste_event(self, bid, text, sid=None):
        self.rex(
            "api", "call", "-s", sid or self.sid, "block.event",
            json.dumps({"block_id": bid, "event": {"type": "paste", "payload": {"text": text}}}),
            raw=True,
        )


class RexueStudioTests(RexueStudioBase):
    def test_layout_proportions_and_responsive_modes(self):
        # 1. Wide ultrawide (220x55) inside Git: 5 tiled panes — outer H(0.78) Diff, Left H(0.23) Rail V(0.58), Center H(0.54)
        wid_220, bid_220 = self.open_tab("tier-220", focus=True)
        self.ready(bid_220, self.main)
        self.resize_block(bid_220, 220, 55)
        st = self.invoke_studio(bid=bid_220, autobalance=True)["created"]
        self.assertEqual(st["mode"], "wide")
        self.assertEqual(st["editor"], bid_220)
        self.assertIsNotNone(st.get("diff"))
        self.assertEqual(len(self.tiled_blocks(wid_220)), 5)
        layout = self.find_window(wid_220)["layers"][0]["layout"]
        sp_diff = find_split_between(layout, st["editor"], st["diff"])
        sp_rail = find_split_between(layout, st["agents"], st["editor"])
        sp_left = find_split_between(layout, st["agents"], st["tasks"])
        sp_work = find_split_between(layout, st["editor"], st["agent"])
        self.assertEqual(sp_diff["direction"], "horizontal")
        self.assertAlmostEqual(sp_diff["ratio"], 0.78, places=3)
        self.assertEqual(sp_rail["direction"], "horizontal")
        self.assertAlmostEqual(sp_rail["ratio"], 0.23, places=3)
        self.assertEqual(sp_left["direction"], "vertical")
        self.assertAlmostEqual(sp_left["ratio"], 0.58, places=3)
        self.assertEqual(sp_work["direction"], "horizontal")
        self.assertAlmostEqual(sp_work["ratio"], 0.54, places=3)

        # 2. Laptop (160x45) inside Git: 5 tiled panes — outer H(0.76) Diff, Left H(0.26) Rail V(0.58), Center V(0.54)
        wid_160, bid_160 = self.open_tab("tier-160", focus=True)
        self.ready(bid_160, self.main)
        self.resize_block(bid_160, 160, 45)
        st160 = self.invoke_studio(bid=bid_160)["created"]
        self.assertEqual(st160["mode"], "laptop")
        self.assertIsNotNone(st160.get("diff"))
        self.assertEqual(len(self.tiled_blocks(wid_160)), 5)
        l160 = self.find_window(wid_160)["layers"][0]["layout"]
        sp_d160 = find_split_between(l160, st160["editor"], st160["diff"])
        self.assertEqual(sp_d160["direction"], "horizontal")
        self.assertAlmostEqual(sp_d160["ratio"], 0.76, places=3)
        self.assertAlmostEqual(find_split_between(l160, st160["agents"], st160["editor"])["ratio"], 0.26, places=3)
        self.assertAlmostEqual(find_split_between(l160, st160["agents"], st160["tasks"])["ratio"], 0.58, places=3)
        sp_w160 = find_split_between(l160, st160["editor"], st160["agent"])
        self.assertEqual(sp_w160["direction"], "vertical")
        self.assertAlmostEqual(sp_w160["ratio"], 0.54, places=3)

        # 3. Split (120x36): 4 tiled panes — H(0.27) -> Left V(0.58), Right V(0.53) stacked Editor/Agent; Diff floats on 'd'
        wid_120, bid_120 = self.open_tab("tier-120", focus=True)
        self.ready(bid_120, self.main)
        self.resize_block(bid_120, 120, 36)
        st120 = self.invoke_studio(bid=bid_120)["created"]
        self.assertEqual(st120["mode"], "split")
        self.assertIsNone(st120.get("diff"))
        self.assertEqual(len(self.tiled_blocks(wid_120)), 4)
        l120 = self.find_window(wid_120)["layers"][0]["layout"]
        self.assertAlmostEqual(find_split_between(l120, st120["agents"], st120["editor"])["ratio"], 0.27, places=3)
        self.assertAlmostEqual(find_split_between(l120, st120["agents"], st120["tasks"])["ratio"], 0.58, places=3)
        sp_w120 = find_split_between(l120, st120["editor"], st120["agent"])
        self.assertEqual(sp_w120["direction"], "vertical")
        self.assertAlmostEqual(sp_w120["ratio"], 0.53, places=3)
        # In split mode, 'd' opens floating Diff (85%x85%) and toggles closed.
        self.keys(st120["agents"], "d")
        self.wait(lambda: any(
            b["flavor"] == "com.rexue.diff.view"
            for layer in self.floating_layers(wid_120) for b in layer["blocks"]
        ))
        self.keys(st120["agents"], "d")
        self.wait(lambda: not self.floating_layers(wid_120))

        # 4. Compact (80x24): V(0.21) top Agents strip over primary workspace, no tiled Tasks or Diff;
        #    't' opens floating Tasks (80%x76%); 'd' opens floating Diff; upgrading to 160x45 migrates cleanly to 5-pane laptop.
        wid_80, bid_80 = self.open_tab("tier-80", focus=True)
        self.ready(bid_80, self.main)
        self.resize_block(bid_80, 80, 24)
        st80 = self.invoke_studio(bid=bid_80)["created"]
        self.assertEqual(st80["mode"], "compact")
        self.assertEqual(len(self.tiled_blocks(wid_80)), 2)
        self.assertIsNone(st80.get("tasks"))
        self.assertIsNone(st80.get("agent"))
        self.assertIsNone(st80.get("diff"))
        l80 = self.find_window(wid_80)["layers"][0]["layout"]
        sp_top = find_split_between(l80, st80["agents"], bid_80)
        self.assertEqual(sp_top["direction"], "vertical")
        self.assertAlmostEqual(sp_top["ratio"], 0.21, places=3)

        # Press 't' in compact Studio Agents -> floating Tasks drawer opens; 'c' syncs theme to floating Tasks too.
        self.keys(st80["agents"], "t")
        self.wait(lambda: any(
            b["flavor"] == "com.rexue.tasks.view"
            for layer in self.floating_layers(wid_80)
            for b in layer["blocks"]
        ))
        float_tasks_layer = next(
            layer for layer in self.floating_layers(wid_80)
            if any(b["flavor"] == "com.rexue.tasks.view" for b in layer["blocks"])
        )
        float_tasks_bid = float_tasks_layer["blocks"][0]["block_id"]
        self.assertTrue(self.call(float_tasks_bid, "info")["studio"])
        self.keys(st80["agents"], "c")
        self.wait(lambda: self.call(st80["agents"], "snapshot")["theme_mode"] == "dark")
        self.wait(lambda: self.call(float_tasks_bid, "info")["theme_mode"] == "dark")
        # Pressing 't' again closes floating Tasks.
        self.keys(st80["agents"], "t")
        self.wait(lambda: not self.floating_layers(wid_80))

        # Upgrade viewport from compact (80x24) -> laptop (160x45): reuses Agents + primary pane cleanly and adds Diff.
        self.resize_block(bid_80, 160, 36)  # rect height ~0.79 => 36/0.79 ~ 46 rows
        st_up = self.invoke_studio(bid=bid_80)["created"]
        self.assertEqual(st_up["mode"], "laptop")
        self.assertEqual(st_up["agents"], st80["agents"])
        self.assertEqual(st_up["editor"], bid_80)
        self.assertIsNotNone(st_up.get("tasks"))
        self.assertIsNotNone(st_up.get("agent"))
        self.assertIsNotNone(st_up.get("diff"))
        self.assertEqual(len(self.tiled_blocks(wid_80)), 5)
        self.assertEqual(self.server_warn_errors(), [])

    def test_pid_reuse_separate_argv_and_config_validation(self):
        # Separate-argv marker scripts proving shell metacharacters are passed literally, never interpolated.
        pwn_file = self.home / "should_not_exist"
        agent_out = self.home / "agent_argv.json"
        editor_out = self.home / "editor_argv.json"
        dump_body = (
            "import json, os, sys, time\n"
            "out = sys.argv[1]\n"
            "with open(out, 'w') as f:\n"
            "    json.dump({'argv': sys.argv[1:], 'cwd': os.getcwd()}, f)\n"
            "time.sleep(60)\n"
        )
        fake_agent = self.make_fake_cli("pi", dump_body, "cfg_agent")
        fake_editor = self.make_fake_cli("myeditor", dump_body, "cfg_editor")
        tricky_arg = f"$(touch {pwn_file}); echo `touch {pwn_file}`"
        self.settings.write_text(
            f'projects = ["~/projects"]\n'
            f'editor = {json.dumps([fake_editor, str(editor_out), tricky_arg])}\n'
            f'agent = {json.dumps([fake_agent, str(agent_out), tricky_arg])}\n',
            encoding="utf-8",
        )

        # Case A: Invoking from plain shell -> preserves shell PID as studio_editor, spawns agent via separate argv.
        wid_a, shell_bid = self.open_tab("from-shell", focus=True)
        self.ready(shell_bid, self.main)
        self.resize_block(shell_bid, 160, 45)
        shell_pid_before = (self.proc_info(shell_bid).get("foreground") or {}).get("pid")
        self.assertIsNotNone(shell_pid_before)

        st_a = self.invoke_studio(bid=shell_bid)["created"]
        self.assertEqual(st_a["editor"], shell_bid)
        self.assertNotEqual(st_a["agent"], shell_bid)
        self.assertEqual((self.proc_info(shell_bid).get("foreground") or {}).get("pid"), shell_pid_before)
        self.wait(lambda: agent_out.exists())
        agent_rec = json.loads(agent_out.read_text(encoding="utf-8"))
        self.assertEqual(agent_rec["argv"], [str(agent_out), tricky_arg])
        self.assertEqual(str(Path(agent_rec["cwd"]).resolve()), str(self.main.resolve()))
        self.assertFalse(pwn_file.exists(), "Shell metacharacters were interpolated!")

        # Case B: Invoking from live running agent (`pi`) -> preserves agent PID as studio_agent, spawns editor.
        live_pi = self.make_fake_cli(
            "pi",
            f"import time\nprint('{osc7501('working', app='pi', msg='Keep PID')}', flush=True)\ntime.sleep(60)\n",
            "live_pi_pid",
        )
        wid_b, pi_bid = self.open_tab("from-agent", command=[live_pi], focus=True)
        self.wait(lambda: ((self.proc_info(pi_bid).get("foreground") or {}).get("script") or "").endswith("/pi"))
        self.resize_block(pi_bid, 160, 45)
        pi_pid_before = (self.proc_info(pi_bid).get("foreground") or {}).get("pid")

        st_b = self.invoke_studio(bid=pi_bid)["created"]
        self.assertEqual(st_b["agent"], pi_bid)
        self.assertNotEqual(st_b["editor"], pi_bid)
        self.assertEqual((self.proc_info(pi_bid).get("foreground") or {}).get("pid"), pi_pid_before)
        self.wait(lambda: editor_out.exists())
        editor_rec = json.loads(editor_out.read_text(encoding="utf-8"))
        self.assertEqual(editor_rec["argv"], [str(editor_out), tricky_arg])
        self.assertFalse(pwn_file.exists(), "Shell metacharacters were interpolated!")

        # Case C: Missing rexue.toml + outside Git repo works gracefully (defaults to clean shells, repo=None).
        self.settings.unlink()
        non_git = self.home / "scratch-dir"
        non_git.mkdir()
        wid_c, ng_bid = self.open_tab("non-git", cwd=non_git, focus=True)
        self.ready(ng_bid, non_git)
        self.resize_block(ng_bid, 160, 45)
        st_c = self.invoke_studio(bid=ng_bid)["created"]
        self.assertIsNone(st_c.get("repo"))
        self.assertEqual(str(Path(st_c["cwd"]).resolve()), str(non_git.resolve()))
        self.assertEqual(len(self.tiled_blocks(wid_c)), 4)
        self.assertEqual(self.server_warn_errors(), [])

        # Negative rexue.toml validation (after confirming zero warnings/errors on all valid flows).
        self.settings.write_text('projects = ["~/projects"]\nunknown = ["x"]\n', encoding="utf-8")
        self.invoke_studio(failure="Expected projects")
        self.settings.write_text('projects = ["~/projects"]\neditor = []\n', encoding="utf-8")
        self.invoke_studio(failure="non-empty editor")
        self.settings.write_text('projects = ["~/projects"]\nagent = [123]\n', encoding="utf-8")
        self.invoke_studio(failure="Invalid agent entry")

    def test_idempotence_partial_close_and_reload_recovery_with_mutated_labels(self):
        wid, bid = self.open_tab("recover-tab", focus=True)
        self.ready(bid, self.main)
        self.resize_block(bid, 160, 45)
        st = self.invoke_studio(bid=bid)["created"]
        self.assertFalse(st["reused"])
        self.assertIsNotNone(st.get("diff"))
        self.assertEqual(len(self.tiled_blocks(wid)), 5)

        # Drag split borders away from Studio ratios, then re-invoke from every pane -> idempotent + recalibrated.
        # Keep editor sized proportionally to its 160x45 laptop tiled slot (rect ~0.562x0.54 => ~90x24).
        self.resize_block(st["editor"], 90, 24)
        self.rex("api", "call", "session.resize_pane", json.dumps({
            "session_id": self.sid, "direction": "horizontal",
            "before_block_id": st["agents"], "after_block_id": st["editor"], "ratio": 0.45,
        }))
        for pane in (st["editor"], st["agent"], st["agents"], st["tasks"], st["diff"]):
            again = self.invoke_studio(bid=pane)["created"]
            self.assertTrue(again["reused"])
            self.assertEqual(again["block_ids"], st["block_ids"])
            self.assertEqual(len(self.tiled_blocks(wid)), 5)
        layout = self.find_window(wid)["layers"][0]["layout"]
        self.assertAlmostEqual(find_split_between(layout, st["agents"], st["editor"])["ratio"], 0.26, places=3)
        self.assertAlmostEqual(find_split_between(layout, st["editor"], st["diff"])["ratio"], 0.76, places=3)

        # Mutate window & pane labels, reload config, re-run -> recovers all 5 panes with zero label reliance.
        self.rex("window", "rename", wid, "mutated-window-label", raw=True)
        for i, pbid in enumerate(st["block_ids"]):
            self.rex("block", "rename", "-s", self.sid, pbid, f"decoy-{i}", raw=True)
        self.rex("config", "reload")
        after_reload = self.invoke_studio(bid=st["editor"])["created"]
        self.assertTrue(after_reload["reused"])
        self.assertEqual(after_reload["block_ids"], st["block_ids"])
        self.assertEqual(len(self.tiled_blocks(wid)), 5)

        # Partial close #1: close Tasks, re-run -> recreates only Tasks, preserves Agents/Diff/Editor/Agent.
        self.rex("api", "call", "block.close", json.dumps({"session_id": self.sid, "block_id": st["tasks"]}))
        self.wait(lambda: len(self.tiled_blocks(wid)) == 4)
        rec_tasks = self.invoke_studio(bid=st["editor"])["created"]
        self.assertFalse(rec_tasks["reused"])
        self.assertEqual(rec_tasks["agents"], st["agents"])
        self.assertEqual(rec_tasks["diff"], st["diff"])
        self.assertEqual(rec_tasks["editor"], st["editor"])
        self.assertEqual(rec_tasks["agent"], st["agent"])
        self.assertNotEqual(rec_tasks["tasks"], st["tasks"])
        self.assertEqual(len(self.tiled_blocks(wid)), 5)

        # Partial close #2: close Agents AND reload config -> recovers via Studio Tasks+Diff fallback without duplicates.
        self.rex("api", "call", "block.close", json.dumps({"session_id": self.sid, "block_id": rec_tasks["agents"]}))
        self.wait(lambda: len(self.tiled_blocks(wid)) == 4)
        self.rex("config", "reload")
        rec_agents = self.invoke_studio(bid=rec_tasks["editor"])["created"]
        self.assertFalse(rec_agents["reused"])
        self.assertEqual(rec_agents["tasks"], rec_tasks["tasks"])
        self.assertEqual(rec_agents["diff"], rec_tasks["diff"])
        self.assertEqual(rec_agents["editor"], rec_tasks["editor"])
        self.assertEqual(rec_agents["agent"], rec_tasks["agent"])
        self.assertNotEqual(rec_agents["agents"], rec_tasks["agents"])
        self.assertEqual(len(self.tiled_blocks(wid)), 5)
        self.assertEqual(self.server_warn_errors(), [])

    def test_studio_agents_cockpit_live_behaviors_and_drawers(self):
        # Create a linked worktree on branch feat/studio with staged, modified, and untracked changes.
        wt_path = self.home / "wt-studio"
        self.git("worktree", "add", "-q", "-b", "feat/studio", str(wt_path))
        (wt_path / "README.md").write_text("# studio fixture\nmodified line\n", encoding="utf-8")
        (wt_path / "staged.txt").write_text("staged\n", encoding="utf-8")
        self.git("add", "staged.txt", cwd=wt_path)
        (wt_path / "untracked.txt").write_text("new\n", encoding="utf-8")

        # Configure a harmless Quick Launcher default agent script.
        launch_marker = self.home / "launched_from_modal.json"
        launch_cli = self.make_fake_cli(
            "pi",
            (
                "import json, sys, time\n"
                f"open({str(launch_marker)!r}, 'w').write(json.dumps(sys.argv[1:]))\n"
                f"print('{osc7501('idle', app='pi', msg='Launched')}', flush=True)\n"
                "time.sleep(60)\n"
            ),
            "launcher_pi",
        )
        self.settings.write_text(
            f'projects = ["~/projects"]\nagent = {json.dumps([launch_cli, "--literal", "$(false)"])}\n',
            encoding="utf-8",
        )

        # Open Studio inside the linked worktree at 160x45.
        wid, editor_bid = self.open_tab("studio-wt", cwd=wt_path, focus=True)
        self.ready(editor_bid, wt_path)
        self.resize_block(editor_bid, 160, 45)
        st = self.invoke_studio(bid=editor_bid)["created"]
        agents_bid = st["agents"]
        tasks_bid = st["tasks"]
        diff_bid = st["diff"]
        studio_agent_bid = st["agent"]
        self.assertIsNotNone(diff_bid)

        # Confirm rexue_agents.lua loaded rexue_studio_theme.lua cleanly (no fallback) and async Git status resolves.
        self.call(agents_bid, "resize", {"columns": 36, "rows": 28})
        self.wait(lambda: self.call(agents_bid, "snapshot").get("git_branch") == "feat/studio")
        snap0 = self.call(agents_bid, "snapshot")
        self.assertTrue(snap0["studio"])
        self.assertTrue(snap0["theme_external"], "rexue_agents.lua fell back instead of loading rexue_studio_theme.lua")
        self.assertTrue(snap0["git_is_worktree"])
        self.assertIn("+1", snap0.get("git_dirty") or "")
        self.assertIn("~1", snap0.get("git_dirty") or "")
        self.assertIn("?1", snap0.get("git_dirty") or "")

        # Spawn background agents in this session:
        # - claude: blocked permission
        # - codex: working with SIGWINCH counter & echo for live-VT peek verification
        # - agy: error
        winch_file = self.home / "codex_winch.txt"
        codex_cli = self.make_fake_cli(
            "codex",
            (
                "import signal, sys, time\n"
                "winches = 0\n"
                "def on_winch(signum, frame):\n"
                "    global winches\n"
                "    winches += 1\n"
                f"    open({str(winch_file)!r}, 'w').write(str(winches))\n"
                "signal.signal(signal.SIGWINCH, on_winch)\n"
                f"open({str(winch_file)!r}, 'w').write('0')\n"
                f"print('{osc7501('working', app='codex', msg='Building feature')}', flush=True)\n"
                "print('CODEX_READY', flush=True)\n"
                "for line in sys.stdin:\n"
                "    print('GOT:' + line.strip(), flush=True)\n"
            ),
            "bg_codex",
        )
        claude_cli = self.make_fake_cli(
            "claude",
            f"import time\nprint('{osc7501('blocked', app='claude-code', kind='permission', msg='Allow bash?')}', flush=True)\ntime.sleep(60)\n",
            "bg_claude",
        )
        agy_cli = self.make_fake_cli(
            "agy",
            f"import time\nprint('{osc7501('error', app='antigravity', msg='Build failed')}', flush=True)\ntime.sleep(60)\n",
            "bg_agy",
        )
        bg_codex_wid, bg_codex_bid = self.open_tab("bg-codex", cwd=wt_path, command=[codex_cli], focus=False)
        bg_claude_wid, bg_claude_bid = self.open_tab("bg-claude", cwd=wt_path, command=[claude_cli], focus=False)
        _, bg_agy_bid = self.open_tab("bg-agy", cwd=wt_path, command=[agy_cli], focus=False)
        self.wait(lambda: "CODEX_READY" in self.rex("capture", "-b", bg_codex_bid, "--trim", raw=True))

        # Second session agent to test 's' scope toggle (session <-> all).
        sid2 = self.rex("new", "other-sess", "-c", str(self.main))["session_id"]
        opencode_cli = self.make_fake_cli(
            "opencode",
            f"import time\nprint('{osc7501('done', app='opencode', msg='Cross-session done')}', flush=True)\ntime.sleep(60)\n",
            "other_opencode",
        )
        _, other_bid = self.open_tab("other-tab", cwd=self.main, sid=sid2, command=[opencode_cli], focus=False)

        # Wait for all 4 session agents (studio_agent pi + bg_claude + bg_agy + bg_codex) to register in Studio rail.
        self.wait(lambda: (
            lambda items: (
                {it["block_id"] for it in items} >= {studio_agent_bid, bg_claude_bid, bg_agy_bid, bg_codex_bid}
                and all(it["source"] == "L1" for it in items if it["block_id"] in {bg_claude_bid, bg_agy_bid, bg_codex_bid})
            )
        )(self.call(agents_bid, "snapshot")["items"]))

        # Verify pinned header + urgency badges + elapsed timer + stalled alert on working agent.
        self.wait(lambda: (
            lambda s: (
                s["counts"].get("stalled", 0) >= 1
                and any(it["block_id"] == bg_codex_bid and it.get("stalled") for it in s["items"])
            )
        )(self.call(agents_bid, "refresh")), timeout=8)
        snap = self.call(agents_bid, "snapshot")
        codex_item = next(it for it in snap["items"] if it["block_id"] == bg_codex_bid)
        self.assertIsNotNone(codex_item.get("elapsed"), f"missing elapsed timer on working agent: {codex_item}")
        self.assertTrue(codex_item.get("stalled"), f"missing stalled flag on working agent: {codex_item}")
        cap = self.rex("capture", "-s", self.sid, "-b", agents_bid, "--trim", raw=True)
        self.assertIn("feat/studio", cap)
        self.assertIn("wt", cap)
        self.assertIn("PERM", cap)
        self.assertIn("ERR", cap)
        self.assertIn("STALL", cap)
        self.assertIn("stall", cap)

        # Scope toggle 's': session -> all (shows cross-session opencode) -> session (hides it).
        self.assertEqual(snap["scope"], "session")
        self.assertNotIn(other_bid, [it["block_id"] for it in snap["items"]])
        self.keys(agents_bid, "s")
        self.wait(lambda: (
            self.call(agents_bid, "snapshot")["scope"] == "all"
            and any(it["block_id"] == other_bid for it in self.call(agents_bid, "snapshot")["items"])
        ))
        self.keys(agents_bid, "s")
        self.wait(lambda: (
            self.call(agents_bid, "snapshot")["scope"] == "session"
            and all(it["block_id"] != other_bid for it in self.call(agents_bid, "snapshot")["items"])
        ))

        # Urgent jump '!' cycles across urgent agents (blocked claude, error agy).
        self.call(agents_bid, "select", {"block_id": bg_codex_bid})
        self.send_text(agents_bid, "!")
        self.wait(lambda: self.call(agents_bid, "snapshot")["selected_id"] == bg_claude_bid)
        self.send_text(agents_bid, "!")
        self.wait(lambda: self.call(agents_bid, "snapshot")["selected_id"] == bg_agy_bid)

        # Enter on Studio's own live Agent CLI focuses it directly with no floating peek.
        self.call(agents_bid, "select", {"block_id": studio_agent_bid})
        self.keys(agents_bid, "enter")
        self.wait(lambda: self.focus() == (wid, studio_agent_bid))
        self.assertIsNone(self.call(agents_bid, "snapshot").get("workspace_id"))

        # Enter on background codex opens floating Live-VT peek strictly over studio_agent's rect with 0 SIGWINCH.
        winch_before = int(winch_file.read_text(encoding="utf-8").strip())
        self.call(agents_bid, "select", {"block_id": bg_codex_bid})
        self.keys(agents_bid, "enter")
        self.wait(lambda: self.call(agents_bid, "snapshot").get("workspace_id") is not None)
        peek_bid = self.call(agents_bid, "snapshot")["workspace_id"]
        self.assertEqual(self.focus(), (wid, peek_bid))
        # Confirm peek bounds match studio_agent's tiled rect.
        w_live = self.find_window(wid)
        agent_rect = find_node(w_live["layers"][0]["layout"], studio_agent_bid)["rect"]
        peek_layer = next(
            layer for layer in w_live["layers"]
            if layer["kind"] == "floating" and any(b["block_id"] == peek_bid for b in layer["blocks"])
        )
        self.assertEqual(peek_layer["bounds"], agent_rect)
        # Forward input through peek and verify 0 SIGWINCH on background agent.
        self.call(peek_bid, "resize", {"columns": 60, "rows": 20})
        self.wait(lambda: "CODEX_READY" in self.call(peek_bid, "format", {"format": "text"})["content"])
        self.rex("send", "--submit", "-s", self.sid, "-b", peek_bid, "hello-peek", raw=True)
        self.wait(lambda: "GOT:hello-peek" in self.call(peek_bid, "format", {"format": "text"})["content"])
        self.assertEqual(int(winch_file.read_text(encoding="utf-8").strip()), winch_before)
        # Background tab stayed intact.
        self.assertEqual(len(self.find_window(bg_codex_wid)["layers"]), 1)

        # Ctrl+] in peek returns focus to Studio rail keeping peek alive; Esc in rail dismisses peek -> Editor.
        self.keys(peek_bid, "ctrl+]")
        self.wait(lambda: self.focus() == (wid, agents_bid))
        self.assertEqual(self.call(agents_bid, "snapshot")["workspace_id"], peek_bid)
        self.keys(agents_bid, "esc")
        self.wait(lambda: self.call(agents_bid, "snapshot").get("workspace_id") is None)
        self.assertEqual(self.focus(), (wid, editor_bid))

        # Native jump 'g' jumps directly to background claude's real tab & pane.
        self.call(agents_bid, "select", {"block_id": bg_claude_bid})
        self.keys(agents_bid, "g")
        self.wait(lambda: self.focus() == (bg_claude_wid, bg_claude_bid))

        # Return to Studio window and test drawers: d (focus tiled Diff, then float after close), n (Notes), t (Tasks).
        self.rex("api", "call", "session.focus_block", json.dumps({"session_id": self.sid, "block_id": agents_bid}))
        self.keys(agents_bid, "d")
        self.wait(lambda: self.focus() == (wid, diff_bid))
        self.assertEqual(self.floating_layers(wid), [])
        # Close tiled Diff -> 'd' falls back to 85%x85% floating Diff overlay and toggles closed.
        self.rex("api", "call", "block.close", json.dumps({"session_id": self.sid, "block_id": diff_bid}))
        self.wait(lambda: all(b["block_id"] != diff_bid for b in self.tiled_blocks(wid)))
        self.rex("api", "call", "session.focus_block", json.dumps({"session_id": self.sid, "block_id": agents_bid}))
        self.keys(agents_bid, "d")
        self.wait(lambda: any(
            b["flavor"] == "com.rexue.diff.view"
            for layer in self.floating_layers(wid) for b in layer["blocks"]
        ))
        diff_layer = next(
            layer for layer in self.floating_layers(wid)
            if any(b["flavor"] == "com.rexue.diff.view" for b in layer["blocks"])
        )
        self.assertEqual(diff_layer["bounds"], [0.075, 0.075, 0.85, 0.85])
        self.keys(agents_bid, "d")
        self.wait(lambda: all(
            b["flavor"] != "com.rexue.diff.view"
            for layer in self.floating_layers(wid) for b in layer["blocks"]
        ))

        self.keys(agents_bid, "n")
        self.wait(lambda: any(
            b["flavor"] == "com.rexue.notes.view"
            for layer in self.floating_layers(wid) for b in layer["blocks"]
        ))
        notes_layer = next(
            layer for layer in self.floating_layers(wid)
            if any(b["flavor"] == "com.rexue.notes.view" for b in layer["blocks"])
        )
        self.assertEqual(notes_layer["bounds"], [0.15, 0.15, 0.7, 0.7])
        self.keys(agents_bid, "n")
        self.wait(lambda: all(
            b["flavor"] != "com.rexue.notes.view"
            for layer in self.floating_layers(wid) for b in layer["blocks"]
        ))

        self.keys(agents_bid, "t")
        self.wait(lambda: self.focus() == (wid, tasks_bid))

        # Quick Launcher '+' modal: opens, spawns configured default agent cleanly in new tab via separate argv.
        self.rex("api", "call", "session.focus_block", json.dumps({"session_id": self.sid, "block_id": agents_bid}))
        if launch_marker.exists():
            launch_marker.unlink()
        win_count_before = len(self.snapshot()["windows"])
        self.send_text(agents_bid, "+")
        self.wait(lambda: self.call(agents_bid, "snapshot")["launcher_open"])
        self.keys(agents_bid, "enter")
        self.wait(lambda: not self.call(agents_bid, "snapshot")["launcher_open"])
        self.wait(lambda: len(self.snapshot()["windows"]) == win_count_before + 1)
        self.wait(lambda: launch_marker.exists())
        self.assertEqual(json.loads(launch_marker.read_text(encoding="utf-8")), ["--literal", "$(false)"])

        # Theme cycle 'c' on Studio Agents syncs live to Studio Tasks across all 4 modes; terminal = 0 RGB.
        for expected in ("dark", "light", "terminal", "auto"):
            self.keys(agents_bid, "c")
            self.wait(lambda e=expected: self.call(agents_bid, "snapshot")["theme_mode"] == e)
            self.wait(lambda e=expected: self.call(tasks_bid, "info")["theme_mode"] == e)
            if expected == "terminal":
                for scheme in ("dark", "light"):
                    self.call(agents_bid, "set_theme", {"scheme": scheme})
                    self.call(tasks_bid, "set_theme", {"scheme": scheme})
                    avt = self.call(agents_bid, "format", {"format": "vt"})["content"]
                    tvt = self.call(tasks_bid, "format", {"format": "vt"})["content"]
                    self.assertIsNone(RGB_RE.search(avt), f"RGB leaked in Studio Agents terminal ({scheme})")
                    self.assertIsNone(RGB_RE.search(tvt), f"RGB leaked in Studio Tasks terminal ({scheme})")

        self.assertEqual(self.server_warn_errors(), [])

    def test_studio_rendered_frame_matrix(self):
        # Open Studio and populate Tasks with ASCII + CJK + emoji + priority + tags.
        wid, editor_bid = self.open_tab("matrix-tab", focus=True)
        self.ready(editor_bid, self.main)
        self.resize_block(editor_bid, 160, 45)
        st = self.invoke_studio(bid=editor_bid)["created"]
        agents_bid = st["agents"]
        tasks_bid = st["tasks"]

        tasks_file = self.home / ".rex/tasks/tasks.md"
        tasks_file.parent.mkdir(parents=True, exist_ok=True)
        tasks_file.write_text(
            "- [ ] [P1] 修复登录超时 Fix auth timeout #bug #后端 🚀\n"
            "- [x] [P2] Polish 🐝 Studio cockpit #ui\n"
            "- [ ] Plain task without metadata\n",
            encoding="utf-8",
        )
        self.call(tasks_bid, "refresh")
        self.wait(lambda: self.call(tasks_bid, "info")["count"] == 3)

        # Matrix viewports -> proportional Studio Agents & Tasks dimensions.
        viewport_sizes = [
            ("220x55", (48, 32), (48, 23)),
            ("160x45", (32, 26), (32, 19)),
            ("120x36", (32, 21), (32, 15)),
            ("80x24", (80, 5), (32, 16)),
        ]
        themes = ("dark", "light", "terminal")

        # Create 12 fake agent stubs with ASCII + CJK + emoji messages across states.
        agent_names = ("claude", "codex", "agy", "pi", "opencode", "grok")
        agent_states = ("blocked", "error", "working", "done", "idle")
        spawned_wids = []

        def ensure_agent_count(target_count):
            while len(spawned_wids) < target_count:
                idx = len(spawned_wids)
                name = agent_names[idx % len(agent_names)]
                state = agent_states[idx % len(agent_states)]
                kind = "permission" if state == "blocked" else None
                msg = f"任务#{idx + 1} build 🚀 {name}"
                cli = self.make_fake_cli(
                    name,
                    f"import time\nprint('{osc7501(state, app=name, kind=kind, msg=msg)}', flush=True)\ntime.sleep(120)\n",
                    f"mat_{idx}",
                )
                twid, _ = self.open_tab(f"tab-中文-{idx + 1}", command=[cli], focus=False)
                spawned_wids.append(twid)
            self.wait(lambda: len(self.call(agents_bid, "snapshot")["items"]) == target_count, timeout=12)

        for count in (0, 1, 5, 12):
            ensure_agent_count(count)
            for vp_name, (aw, ah), (tw, th) in viewport_sizes:
                self.call(agents_bid, "resize", {"columns": aw, "rows": ah})
                self.call(tasks_bid, "resize", {"columns": tw, "rows": th})
                for mode in themes:
                    self.call(agents_bid, "set_theme_mode", {"mode": mode})
                    self.wait(lambda m=mode: self.call(tasks_bid, "info")["theme_mode"] == m)
                    scheme = "light" if mode == "light" else "dark"
                    self.call(agents_bid, "set_theme", {"scheme": scheme})
                    self.call(tasks_bid, "set_theme", {"scheme": scheme})
                    avt = self.call(agents_bid, "format", {"format": "vt"})["content"]
                    tvt = self.call(tasks_bid, "format", {"format": "vt"})["content"]
                    aplain = ANSI_STRIP_RE.sub("", avt)
                    tplain = ANSI_STRIP_RE.sub("", tvt)

                    # Valid non-empty frames with zero line width overflow.
                    self.assertTrue(aplain.strip(), f"empty agents frame {vp_name} {mode} n={count}")
                    self.assertTrue(tplain.strip(), f"empty tasks frame {vp_name} {mode} n={count}")
                    for ln in aplain.splitlines():
                        self.assertLessEqual(cell_width(ln), aw, f"agents overflow {vp_name} {mode} n={count}: {ln!r}")
                    for ln in tplain.splitlines():
                        self.assertLessEqual(cell_width(ln), tw, f"tasks overflow {vp_name} {mode} n={count}: {ln!r}")

                    # Clean bee sprites rendered when agents > 0 (or queen when empty sidebar).
                    if count > 0 and ah >= 4:
                        self.assertRegex(aplain, r"[▀▄█▖▗▘▝]", f"missing bee sprite {vp_name} {mode} n={count}")
                    if count == 0 and ah >= 10:
                        self.assertRegex(aplain, r"[▀▄█]", f"missing queen sprite {vp_name} {mode}")

                    # Strict 0-RGB in terminal mode; calm adaptive RGB present in dark/light modes (tasks always, agents when populated/urgent).
                    if mode == "terminal":
                        self.assertIsNone(RGB_RE.search(avt), f"RGB leaked in agents terminal {vp_name} n={count}")
                        self.assertIsNone(RGB_RE.search(tvt), f"RGB leaked in tasks terminal {vp_name} n={count}")
                    else:
                        self.assertIsNotNone(RGB_RE.search(tvt), f"missing RGB in tasks {mode} {vp_name} n={count}")
                        if count > 0:
                            self.assertIsNotNone(RGB_RE.search(avt), f"missing RGB in agents {mode} {vp_name} n={count}")

        self.assertEqual(self.server_warn_errors(), [])

    def test_studio_kitty_image_offsets_and_diff_forward(self):
        # Verify Studio Agents controller offsets Kitty PNG bee/queen rows below the pinned header
        # so PNG icons never cover the Session/Git/Urgency header in sidebar or compact strip modes.
        cli = self.make_fake_cli(
            "pi",
            f"import time\nprint('{osc7501('working', app='pi', msg='Kitty offset test')}', flush=True)\ntime.sleep(60)\n",
            "kitty_offset_pi",
        )
        _, pi_bid = self.open_tab("kitty-pi", command=[cli], focus=False)
        opened = self.rex("api", "call", "session.new_block", json.dumps({
            "session_id": self.sid,
            "label": "Studio · Agents",
            "flavor": "rexue.agents.view",
            "options": {
                "session_id": self.sid,
                "scope": "session",
                "studio": True,
                "studio_diff": "diff-stub-id",
                "image_target": self.bid,
            },
        }))
        ctrl = opened["block_id"]
        self.wait(lambda: any(it["block_id"] == pi_bid for it in self.call(ctrl, "snapshot")["items"]))
        self.assertEqual(self.call(ctrl, "snapshot")["studio_diff"], "diff-stub-id")

        # Sidebar (36x24, hdr_rows=4): first bee image starts at full-pane row 5 (hdr_rows + 1).
        self.call(ctrl, "resize", {"columns": 36, "rows": 24})
        self.call(ctrl, "format", {"format": "vt"})
        sb_imgs = self.call(ctrl, "image_frame")["images"]
        self.assertTrue(sb_imgs, "expected sidebar Kitty bee image slots")
        self.assertEqual(sb_imgs[0]["agent"], "pi")
        self.assertEqual(sb_imgs[0]["y"], 5)

        # Compact strip (80x5, hdr_rows=1): first bee image starts at full-pane row 2.
        self.call(ctrl, "resize", {"columns": 80, "rows": 5})
        self.call(ctrl, "format", {"format": "vt"})
        st_imgs = self.call(ctrl, "image_frame")["images"]
        self.assertTrue(st_imgs, "expected compact strip Kitty bee image slots")
        self.assertEqual(st_imgs[0]["agent"], "pi")
        self.assertEqual(st_imgs[0]["y"], 2)
        self.assertEqual(self.server_warn_errors(), [])

    def test_studio_tasks_priorities_tags_compat_sync_and_conflict(self):
        # Seed plain backward-compatible tasks.md before opening Studio.
        tasks_file = self.home / ".rex/tasks/tasks.md"
        tasks_file.parent.mkdir(parents=True, exist_ok=True)
        tasks_file.write_text("- [ ] Plain legacy open\n- [x] Plain legacy done\n", encoding="utf-8")

        wid, editor_bid = self.open_tab("tasks-sync-tab", focus=True)
        self.ready(editor_bid, self.main)
        self.resize_block(editor_bid, 160, 45)
        st = self.invoke_studio(bid=editor_bid)["created"]
        studio_tasks = st["tasks"]
        self.call(studio_tasks, "resize", {"columns": 36, "rows": 22})
        self.wait(lambda: self.call(studio_tasks, "info")["count"] == 2)

        # Open a second standalone Tasks pane in another tab.
        _, other_shell = self.open_tab("sibling-tasks-tab", focus=True)
        self.ready(other_shell, self.main)
        sibling = self.rex("do", "test_rexue", "-s", self.sid, "-b", other_shell,
                           "--args", json.dumps({"action": "tasks", "answers": []}))["created"]["block_ids"][0]
        self.call(sibling, "resize", {"columns": 36, "rows": 22})
        self.wait(lambda: self.call(sibling, "info")["count"] == 2)

        # Add tagged task in Studio Tasks -> plain tasks stay untouched and sibling syncs immediately.
        self.keys(studio_tasks, "a")
        self.paste_event(studio_tasks, "Fix API latency #bug #后端")
        self.keys(studio_tasks, "enter")
        self.wait(lambda: self.call(studio_tasks, "info")["count"] == 3)
        self.wait(lambda: self.call(sibling, "info")["count"] == 3)

        # Cycle priority on task 3 -> P1 -> P2 -> P3 -> None -> P1.
        for exp in ("P1", "P2", "P3", None, "P1"):
            self.keys(studio_tasks, "p")
            self.wait(lambda p=exp: self.call(studio_tasks, "info")["tasks"][2].get("priority") == p)
        self.wait(lambda: self.call(sibling, "info")["tasks"][2].get("priority") == "P1")

        # Verify disk format: legacy plain lines preserved byte-for-byte + canonical [P1] written.
        raw_md = tasks_file.read_text(encoding="utf-8")
        self.assertEqual(
            raw_md,
            "- [ ] Plain legacy open\n"
            "- [x] Plain legacy done\n"
            "- [ ] [P1] Fix API latency #bug #后端\n",
        )

        # Tag filter 'f' and live '/' filter.
        self.keys(studio_tasks, "f")
        self.wait(lambda: self.call(studio_tasks, "info")["filter"].get("tag") == "#bug")
        self.assertEqual(self.call(studio_tasks, "info")["filter"]["visible_count"], 1)
        self.keys(studio_tasks, "esc")
        self.wait(lambda: not self.call(studio_tasks, "info")["filter"]["active"])
        self.keys(studio_tasks, "/")
        self.paste_event(studio_tasks, "后端")
        self.wait(lambda: self.call(studio_tasks, "info")["filter"]["visible_count"] == 1)
        self.keys(studio_tasks, "esc")
        self.wait(lambda: self.call(studio_tasks, "info")["filter"]["visible_count"] == 3)

        # Mid-edit sibling preserves draft on broadcast; external disk edit triggers conflict protection.
        self.keys(sibling, "a")
        self.paste_event(sibling, "Sibling draft")
        self.wait(lambda: self.call(sibling, "info")["edit_text"] == "Sibling draft")
        self.keys(studio_tasks, "a")
        self.paste_event(studio_tasks, "From Studio #ui")
        self.keys(studio_tasks, "enter")
        self.wait(lambda: "another Tasks pane" in (self.call(sibling, "info").get("notice") or ""))
        self.assertTrue(self.call(sibling, "info")["editing"])
        self.assertEqual(self.call(sibling, "info")["edit_text"], "Sibling draft")
        self.keys(sibling, "esc")
        self.wait(lambda: not self.call(sibling, "info")["editing"] and self.call(sibling, "info")["count"] == 4)

        # External disk edit triggers conflict protection without overwriting external file.
        external_content = "- [ ] External override\n"
        tasks_file.write_text(external_content, encoding="utf-8")
        self.keys(studio_tasks, "a")
        self.paste_event(studio_tasks, "Conflicting draft")
        self.keys(studio_tasks, "enter")
        self.wait(lambda: "changed on disk" in (self.call(studio_tasks, "info").get("error") or ""))
        self.assertEqual(tasks_file.read_text(encoding="utf-8"), external_content)
        self.assertEqual(self.server_warn_errors(), [])


class RexueStudioLimit(RexueStudioBase):
    server_args = ("--max-panes", "3")

    def test_max_panes_atomic_rollback(self):
        wid, bid = self.focus()
        self.resize_block(bid, 160, 45)
        self.assertEqual(len(self.tiled_blocks(wid)), 1)
        self.invoke_studio(bid=bid, failure="Could not open Studio")
        # Atomic rollback leaves only the original invoking pane intact.
        blocks = self.tiled_blocks(wid)
        self.assertEqual([b["block_id"] for b in blocks], [bid])


if __name__ == "__main__":
    unittest.main(verbosity=2)
