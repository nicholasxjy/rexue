"""Exercise the registered Lua actions on a private Rex server with real Git."""

import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]


class RexueBase(unittest.TestCase):
    config = "driver.lua"
    server_args = ()

    def before_server_start(self):
        pass

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = home = Path(tmp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "GIT_", "XDG_"))}
        self.env.update(HOME=str(home), LC_ALL="C", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        self.endpoint = "unix://" + str(home / "test.sock")
        for f in ("rexue.lua", "rexue_theme.lua", "rexue_diff.lua", "rexue_diff_git.lua",
                  "rexue_diff_syntax.lua", "rexue_diff_sbs.lua",
                  "examples/init.lua", "examples/rexue.toml", "tests/driver.lua"):
            shutil.copy(ROOT / f, home)
        for module in ROOT.glob("rexue_agents*.lua"):
            shutil.copy(module, home)
        for module in ROOT.glob("rexue_notes*.lua"):
            shutil.copy(module, home)
        for module in ROOT.glob("rexue_tasks*.lua"):
            shutil.copy(module, home)
        self.settings = home / "rexue.toml"
        self.before_server_start()
        self.log = (home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = subprocess.Popen([
            "rex", "server", "run", "--listen", self.endpoint, "--restore=false",
            "--config", home / self.config, "--state-dir", home / "state", *self.server_args,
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

    def wait(self, condition, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(0.05)
        self.log.seek(0)
        self.fail("Timed out waiting for Rex\n" + self.log.read()[-1200:])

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

    def wait_for_diff_plugin(self):
        self.wait_for_plugin("com.rexue.diff.view")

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

    def git_bytes(self, *args, cwd=None):
        return subprocess.check_output(["git", "-C", cwd or self.main, *args], env=self.env)

    def repo(self, name):
        path = self.home / name
        path.mkdir(parents=True)
        self.git("init", "-q", "-b", "main", cwd=path)
        (path / "tracked").write_text("fixture")
        self.git("add", "tracked", cwd=path)
        self.commit(path)
        return path

    def commit(self, path, message="fixture"):
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "--allow-empty", "-qm", message, cwd=path)

    def invoke(self, *answers, action="worktrees", sid=None, bid=None, failure=None, **options):
        payload = json.dumps(dict(action=action, answers=answers, **options), default=str)
        return self.rex("do", "test_rexue", "-s", sid or self.sid, "-b", bid or self.bid, "--args", payload, failure=failure)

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


class RexueStudio(RexueBase):
    config = "init.lua"

    def test_studio_reuses_side_panes_across_focus_changes_and_reload(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        wid, main = self.focus()

        def main_pid():
            return json.loads(self.rex("block", "call", "-b", main, "process", raw=True))["foreground"]["pid"]

        pid = main_pid()
        self.rex("zoom", main, "--on", raw=True)

        def apply(bid):
            result = self.rex("do", "rexue_studio", "-s", self.sid, "-b", bid, "--origin", "palette")
            self.assertEqual(self.focus(), (wid, main))
            window, = self.snapshot()["windows"]
            self.assertFalse(window.get("tiled_zoomed_block_id"))
            layer, = window["layers"]
            agents, diff, tasks = result["block_ids"]
            self.assertEqual([b["block_id"] for b in layer["blocks"]], [agents, main, diff, tasks])
            labels = {b["block_id"]: b["label"] for b in layer["blocks"]}
            self.assertEqual(labels[agents], "app · Session")
            self.assertEqual(labels[tasks], "app · Tasks")
            outer = layer["layout"]["split"]
            inner = outer["before"]["split"]
            sidebar = outer["after"]["split"]
            self.assertEqual((outer["direction"], outer["ratio"]), ("horizontal", 0.8))
            self.assertEqual((inner["direction"], inner["ratio"]), ("vertical", 0.15))
            self.assertEqual((sidebar["direction"], sidebar["ratio"]), ("vertical", 0.5))
            self.assertEqual((inner["before"]["block_id"], inner["after"]["block_id"]), (agents, main))
            self.assertEqual((sidebar["before"]["block_id"], sidebar["after"]["block_id"]), (diff, tasks))
            self.assertEqual(main_pid(), pid)
            return agents, diff, tasks

        agents, diff, tasks = apply(main)
        self.rex("focus", diff, raw=True)
        self.assertEqual(apply(diff), (agents, diff, tasks))
        self.rex("focus", tasks, raw=True)
        self.assertEqual(apply(tasks), (agents, diff, tasks))
        self.rex("config", "reload")
        self.assertEqual(apply(main), (agents, diff, tasks))

        self.rex("block", "close", agents, raw=True)
        new_agents, same_diff, same_tasks = apply(main)
        self.assertNotEqual(agents, new_agents)
        self.assertEqual((same_diff, same_tasks), (diff, tasks))
        agents = new_agents

        for do_reload in (False, True):
            self.rex("block", "close", tasks, raw=True)
            if do_reload:
                self.rex("config", "reload")
            same_agents, same_diff, new_tasks = apply(main)
            self.assertEqual((same_agents, same_diff), (agents, diff))
            self.assertNotEqual(tasks, new_tasks)
            tasks = new_tasks

        for do_reload in (False, True):
            self.rex("block", "close", diff, raw=True)
            if do_reload:
                self.rex("config", "reload")
            same_agents, new_diff, same_tasks = apply(main)
            self.assertEqual((same_agents, same_tasks), (agents, tasks))
            self.assertNotEqual(diff, new_diff)
            diff = new_diff

    def test_studio_full_pane_coverage_dark_light_and_ui_regressions(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        import unicodedata

        dark_bgs = {
            "#07090F", "#0C101B", "#101626", "#162036", "#0D2538", "#111829",
            "#112238", "#300E1B", "#2B1E08", "#0B2233", "#06080D",
            "#0C1E36", "#07241D", "#2A0D19", "#163961", "#0D4536", "#4E152D",
            "#0E1C2E", "#122B4A", "#0B3329", "#3B1323", "#2B1D08", "#162B42",
        }

        def char_w(ch):
            if ord(ch) < 0x20 or ord(ch) == 0x7F or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
                return 0
            return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1

        def parse_vt(vt, w, h):
            bgs = [["default"] * w for _ in range(h)]
            chars = [[" "] * w for _ in range(h)]
            r, c, cur_bg = 0, 0, "default"
            i, n = 0, len(vt)
            rgb_bgs = set()
            while i < n:
                ch = vt[i]
                if ch == "\x1b" and i + 1 < n and vt[i + 1] == "[":
                    j = i + 2
                    while j < n and not (0x40 <= ord(vt[j]) <= 0x7E):
                        j += 1
                    params, final = vt[i + 2:j], vt[j] if j < n else ""
                    i = j + 1
                    if final == "m":
                        nums = [int(p) if p.isdigit() else 0 for p in re.split(r"[;:]", params)] if params else [0]
                        k = 0
                        while k < len(nums):
                            code = nums[k]
                            if code == 0 or code == 49:
                                cur_bg = "default"
                            elif 40 <= code <= 47 or 100 <= code <= 107:
                                cur_bg = f"ansi:{code}"
                            elif code == 48 and k + 2 < len(nums) and nums[k + 1] == 5:
                                cur_bg = f"ansi:{nums[k + 2]}"
                                k += 2
                            elif code == 48 and k + 4 < len(nums) and nums[k + 1] == 2:
                                hx = f"#{nums[k + 2]:02X}{nums[k + 3]:02X}{nums[k + 4]:02X}"
                                cur_bg = hx
                                rgb_bgs.add(hx)
                                k += 4
                            k += 1
                    elif final in ("H", "f"):
                        ps = params.split(";") if params else []
                        r = max(0, (int(ps[0]) if len(ps) >= 1 and ps[0].isdigit() else 1) - 1)
                        c = max(0, (int(ps[1]) if len(ps) >= 2 and ps[1].isdigit() else 1) - 1)
                elif ch == "\r":
                    c = 0
                    i += 1
                elif ch == "\n":
                    r += 1
                    c = 0
                    i += 1
                else:
                    cw = char_w(ch)
                    if cw > 0 and 0 <= r < h and c + cw <= w:
                        chars[r][c] = ch
                        bgs[r][c] = cur_bg
                        if cw == 2:
                            chars[r][c + 1] = ""
                            bgs[r][c + 1] = cur_bg
                        c += cw
                    i += 1
            plain = ["".join(row) for row in chars]
            def_cells = sum(1 for row in bgs for cell in row if cell == "default")
            return plain, bgs, rgb_bgs, def_cells

        def bcall(bid, method, args=None):
            cmd = ["block", "call", "-s", self.sid, "-b", bid, method]
            if args is not None:
                cmd.append(json.dumps(args))
            out = self.rex(*cmd, raw=True)
            return json.loads(out) if out.strip() else {}

        # Seed repo with no-newline file + big-stats file (+150 -120) for Diff bg-hole & stat tests.
        (self.main / "no_nl.lua").write_bytes(b"local a = 1\nlocal b = 2")
        (self.main / "big_stats_long_filename_check.txt").write_text("\n".join(f"old {i}" for i in range(120)) + "\n")
        self.git("add", "no_nl.lua", "big_stats_long_filename_check.txt")
        self.commit(self.main, "seed studio audit")
        (self.main / "no_nl.lua").write_bytes(b"local a = 1\nlocal b = 999")
        (self.main / "big_stats_long_filename_check.txt").write_text("\n".join(f"new {i}" for i in range(150)) + "\n")

        # Seed Tasks with exact text_w=26 line for 32x10 edit cursor bounds regression.
        tasks_file = self.home / ".rex/tasks/tasks.md"
        tasks_file.parent.mkdir(parents=True, exist_ok=True)
        tasks_file.write_text("\n".join(
            ["- [ ] " + ("A" * 26), "- [x] Done 中文 task 🚀"] + [f"- [ ] Filler {i}" for i in range(3, 12)]
        ) + "\n")

        # Seed 8 agents (diverse states + scroll) so side-card collision, ↓ anchor, and Activity U+FFFD are exercised.
        def spawn_agent(name, label, osc=None):
            p = self.home / "bin" / name
            p.parent.mkdir(parents=True, exist_ok=True)
            body = "import time\n"
            if osc:
                body += f"print('{osc}', flush=True)\nprint('\\033[32mLIVE\\033[0m', flush=True)\n"
            body += "time.sleep(60)\n"
            p.write_text("#!/usr/bin/env python3\n" + body)
            p.chmod(0o755)
            tab = self.rex("window", "new", label, "-s", self.sid, "-c", str(self.main),
                           "--shell=none", "--", str(p))
            return tab["block_ids"][0]

        _, main = self.focus()
        codex_bid = spawn_agent("codex", "work-tab", "\\033]7501;state=working:app=codex\\033\\\\")
        spawn_agent("claude", "blk-tab", "\\033]7501;state=blocked:kind=permission:app=claude\\033\\\\")
        for i in range(6):
            spawn_agent("pi", f"bee-{i}")
        self.rex("focus", main, raw=True)

        strip, diff, tasks = self.rex("do", "rexue_studio", "-s", self.sid, "-b", main, "--origin", "palette")["block_ids"]
        self.wait(lambda: len(bcall(strip, "refresh")["items"]) == 8)
        self.wait(lambda: bcall(diff, "info").get("file_count", 0) >= 2)
        self.wait(lambda: bcall(tasks, "info").get("count") == 11)

        # Open floating dev_owner view on codex.
        bcall(strip, "select", {"block_id": codex_bid})
        bcall(strip, "jump", {"block_id": codex_bid})
        self.wait(lambda: bcall(strip, "snapshot").get("workspace_id") is not None)
        dev_bid = bcall(strip, "snapshot")["workspace_id"]
        bcall(dev_bid, "resize", {"columns": 80, "rows": 14})
        self.wait(lambda: "LIVE" in bcall(dev_bid, "format", {"format": "text"})["content"])

        # 1. Full-pane coverage + Dark <-> Light auto adaptation across ALL 4 Studio views (0 dark leaks in light).
        views = [
            ("strip", strip, 90, 7),
            ("dev_owner", dev_bid, 80, 14),
            ("diff", diff, 42, 24),
            ("tasks", tasks, 42, 12),
        ]
        for vname, bid, w, h in views:
            bcall(bid, "resize", {"columns": w, "rows": h})
            vts = {}
            for mode in ("dark", "light"):
                bcall(bid, "set_theme", {"scheme": mode})
                if vname != "dev_owner":
                    bcall(bid, "refresh")
                vt = bcall(bid, "format", {"format": "vt"})["content"]
                plain, bgs, rgb_bgs, def_cells = parse_vt(vt, w, h)
                self.assertEqual(def_cells, 0, f"{vname} {mode} had {def_cells} unpainted cells")
                self.assertNotIn("\ufffd", "\n".join(plain), f"{vname} {mode} emitted U+FFFD")
                if mode == "light":
                    leaked = sorted(rgb_bgs & dark_bgs)
                    self.assertEqual(leaked, [], f"{vname} leaked dark bgs in light mode: {leaked}")
                vts[mode] = vt
            self.assertNotEqual(vts["dark"], vts["light"], f"{vname} failed to adapt Dark<->Light")
            bcall(bid, "set_theme", {"scheme": "dark"})

        # 2. Agents regressions: strip.scheme propagates to dev_owner; link-lost dock has uniform error bg;
        #    no '┃›' or 'unknown›' collisions; ↓ sits on row 5 in 5-row below mode; Board has no U+FFFD & keeps 'q quit'.
        bcall(strip, "set_scheme", {"scheme": "light"})
        self.assertEqual(bcall(dev_bid, "snapshot")["scheme"], "light")
        bcall(strip, "set_scheme", {"scheme": "auto"})
        self.rex("block", "close", "-s", self.sid, codex_bid, raw=True)
        self.rex("send-key", "-s", self.sid, "-b", dev_bid, "a", raw=True)
        self.wait(lambda: not bcall(dev_bid, "snapshot")["interact"])
        bcall(dev_bid, "resize", {"columns": 80, "rows": 12})
        plain_lost, bgs_lost, _, def_lost = parse_vt(bcall(dev_bid, "format", {"format": "vt"})["content"], 80, 12)
        self.assertEqual(def_lost, 0)
        self.assertNotIn("#101626", set(bgs_lost[-1]))
        bcall(strip, "dev_reset", {"main": main})

        bcall(strip, "select", {"index": 4})
        for w, h in ((90, 7), (120, 8), (80, 5)):
            bcall(strip, "resize", {"columns": w, "rows": h})
            plain_s, _, _, def_s = parse_vt(bcall(strip, "format", {"format": "vt"})["content"], w, h)
            self.assertEqual(def_s, 0)
            for ln in plain_s:
                self.assertNotIn("┃›", ln)
                self.assertNotIn("unknown›", ln)
            if (w, h) == (80, 5):
                self.assertIn("↓", plain_s[4])
            elif (w, h) == (90, 7):
                self.assertIn("↓", plain_s[5])

        board_bid = json.loads(self.rex("api", "call", "-s", self.sid, "session.new_block", json.dumps({
            "session_id": self.sid, "label": "BoardReg", "flavor": "rexue.agents.view",
            "options": {"session_id": self.sid, "scope": "session"},
        }), raw=True))["block_id"]
        self.wait(lambda: len(bcall(board_bid, "refresh")["items"]) >= 7)
        for w in (60, 88):
            bcall(board_bid, "resize", {"columns": w, "rows": 24})
            plain_b, _, _, def_b = parse_vt(bcall(board_bid, "format", {"format": "vt"})["content"], w, 24)
            self.assertEqual(def_b, 0)
            self.assertNotIn("\ufffd", "\n".join(plain_b))
            self.assertIn("q", plain_b[-1])
            self.assertIn("quit", plain_b[-1])
        self.rex("block", "close", "-s", self.sid, board_bid, raw=True)

        # 3. Diff regressions: narrow header keeps ◢ DIFF ◤ & hides auto·uni; big-stats spacing; sep_pane row 2 & meta bg-holes.
        bcall(diff, "resize", {"columns": 34, "rows": 20})
        plain_d34, _, _, def_d34 = parse_vt(bcall(diff, "format", {"format": "vt"})["content"], 34, 20)
        self.assertEqual(def_d34, 0)
        self.assertIn("◢ DIFF ◤", plain_d34[0])
        self.assertNotIn("auto·uni", plain_d34[0])
        self.assertTrue(any(" +150" in ln for ln in plain_d34), plain_d34)
        self.assertIn("? help", plain_d34[-1])

        self.rex("send-key", "-s", self.sid, "-b", diff, "/", raw=True)
        self.rex("send", "-s", self.sid, "-b", diff, "--", "no_nl", raw=True)
        self.rex("send-key", "-s", self.sid, "-b", diff, "enter", "esc", raw=True)
        self.wait(lambda: bcall(diff, "info").get("selected_path") == "no_nl.lua")
        bcall(diff, "resize", {"columns": 104, "rows": 20})
        plain_d104, bgs_d104, _, def_d104 = parse_vt(bcall(diff, "format", {"format": "vt"})["content"], 104, 20)
        self.assertEqual(def_d104, 0)
        sep_col = sum(char_w(ch) for ch in plain_d104[2][:plain_d104[2].index("│")])
        self.assertEqual(bgs_d104[1][sep_col], bgs_d104[1][sep_col + 1])  # row 2 separator matches sub_bg
        meta_idx = next(i for i, ln in enumerate(plain_d104) if "No newline" in ln)
        self.assertNotIn("#07090F", set(bgs_d104[meta_idx][sep_col + 1:103]))  # no ctx gutter hole

        # 4. Tasks regressions: flush chrome, bounded edit cursor at exact text_w=26 fill (32x10), single-header help, ↺ undo.
        bcall(tasks, "resize", {"columns": 32, "rows": 10})
        for _ in range(15):
            si = bcall(tasks, "info").get("selected_index")
            if si == 1:
                break
            self.rex("send-key", "-s", self.sid, "-b", tasks, "k" if (si is None or si > 1) else "j", raw=True)
        self.rex("send-key", "-s", self.sid, "-b", tasks, "e", raw=True)
        self.wait(lambda: bcall(tasks, "info")["editing"])
        plain_te, bgs_te, _, def_te = parse_vt(bcall(tasks, "format", {"format": "vt"})["content"], 32, 10)
        self.assertEqual(def_te, 0)
        self.assertIn("TASKS", plain_te[0])
        self.assertNotEqual(plain_te[-1].strip(), "")
        for r_idx, ln in enumerate(plain_te):
            if "AAA" in ln:
                self.assertNotEqual(bgs_te[r_idx][30], "#00F0FF")  # cursor must not spill into col 31 gutter
                self.assertNotEqual(bgs_te[r_idx][31], "#00F0FF")
        self.rex("send-key", "-s", self.sid, "-b", tasks, "esc", raw=True)
        self.wait(lambda: not bcall(tasks, "info")["editing"])
        self.rex("send-key", "-s", self.sid, "-b", tasks, "d", raw=True)
        self.wait(lambda: bcall(tasks, "info")["can_undo_delete"])
        undo_txt = bcall(tasks, "format", {"format": "text"})["content"]
        self.assertIn("↺", undo_txt)
        self.assertNotIn("⚡", undo_txt)
        self.rex("send-key", "-s", self.sid, "-b", tasks, "u", raw=True)
        self.wait(lambda: not bcall(tasks, "info")["can_undo_delete"])
        bcall(tasks, "set_scheme", {"scheme": "light"})
        self.rex("send-key", "-s", self.sid, "-b", tasks, "shift+/", raw=True)
        self.wait(lambda: bcall(tasks, "info")["help"])
        help_lines = bcall(tasks, "format", {"format": "text"})["content"].splitlines()
        self.assertIn("Shortcuts", help_lines[0])
        self.assertNotIn("TASKS", help_lines[1])
        self.rex("send-key", "-s", self.sid, "-b", tasks, "esc", raw=True)
        self.wait(lambda: not bcall(tasks, "info")["help"])
        self.assertEqual(bcall(tasks, "info")["scheme"], "light")
        bcall(tasks, "set_scheme", {"scheme": "ansi"})
        ansi_vt = bcall(tasks, "format", {"format": "vt"})["content"]
        self.assertIsNone(re.search(r"\x1b\[[0-9;]*(?:38|48);2;", ansi_vt))

        # 5. Kitty PTY CSI ?997;2n / ?997;1n live Dark <-> Light switching.
        png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4v1vlPwAHeQLer/c4+QAAAABJRU5ErkJggg=="
        names = ("queen", "pi", "agy", "codex", "claude", "opencode", "grok")
        (self.home / "rexue_bees.json").write_text(json.dumps({n: [png] * 5 for n in names}))
        ktab = self.rex(
            "window", "new", "Kitty997", "-s", self.sid, "-c", str(self.main), "--shell=none", "--",
            "rex", "-S", self.endpoint, "--autostart=false", "do", str(self.home / "rexue_agents_kitty.lua"),
            "-s", self.sid, "--args", json.dumps({"scope": "session", "dev_main": main, "label": "Kitty997"}),
        )
        khost = ktab["block_ids"][0]
        bcall(khost, "resize", {"columns": 90, "rows": 7})
        self.wait(lambda: "48;2;7;9;15" in bcall(khost, "format", {"format": "vt"})["content"])
        bcall(khost, "write", {"data": "\x1b[?997;2n"})
        self.wait(lambda: "48;2;247;249;253" in bcall(khost, "format", {"format": "vt"})["content"])
        bcall(khost, "write", {"data": "\x1b[?997;1n"})
        self.wait(lambda: "48;2;7;9;15" in bcall(khost, "format", {"format": "vt"})["content"])
        self.rex("send-key", "-s", self.sid, "-b", khost, "q", raw=True)
        self.wait(lambda: all(b["block_id"] != khost for w in self.snapshot()["windows"] for l in w["layers"] for b in l["blocks"]))

        self.log.flush()
        self.log.seek(0)
        warns = [ln for ln in self.log.read().splitlines()
                 if " WARN " in ln or " ERROR " in ln or "lua error" in ln.lower()]
        self.assertEqual(warns, [])


class RexueStudioLimit(RexueBase):
    config = "init.lua"
    server_args = ("--max-panes", "2")

    def test_studio_rolls_back_when_second_split_fails(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        before = self.snapshot()["windows"]
        self.rex("do", "rexue_studio", "-s", self.sid, "--origin", "palette", failure="limit reached")
        self.assertEqual(self.snapshot()["windows"], before)


class RexueStudioThirdSplitLimit(RexueBase):
    config = "init.lua"
    server_args = ("--max-panes", "3")

    def test_studio_rolls_back_when_third_split_fails(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        before = self.snapshot()["windows"]
        self.rex("do", "rexue_studio", "-s", self.sid, "--origin", "palette", failure="limit reached")
        self.assertEqual(self.snapshot()["windows"], before)


class RexueAgentsCLI(RexueBase):
    config = "init.lua"

    def test_agents_all_opens_without_a_client_tab_switch(self):
        self.wait_for_plugin("rexue.agents.view")
        wid, bid = self.focus()
        board = self.rex("do", "rexue_agents_all", "-s", self.sid, "-b", bid)
        self.assertEqual(self.focus(), (wid, board["block_id"]))
        tiled, layer = self.snapshot()["windows"][0]["layers"]
        self.assertEqual(tiled["layout"]["block_id"], bid)
        self.assertEqual((layer["kind"], layer["layer_id"]), ("floating", board["layer_id"]))


class Rexue(RexueBase):

    def before_server_start(self):
        if self._testMethodName == "test_agents_live_o1_sampling_idle_redraw_and_cleanup":
            self.format_trace_file = self.home / "format_trace.log"
            agents_copy = self.home / "rexue_agents.lua"
            orig_src = agents_copy.read_text()
            wrapper = (
                f'local _orig_rex_call = rex.call\n'
                f'local _trace_path = {json.dumps(str(self.format_trace_file))}\n'
                f'rex.call = function(name, args)\n'
                f'  if name == "block.method" and type(args) == "table" and args.method == "format" then\n'
                f'    local f = io.open(_trace_path, "a")\n'
                f'    if f then\n'
                f'      f:write(tostring(args.block_id) .. "\\n")\n'
                f'      f:close()\n'
                f'    end\n'
                f'  end\n'
                f'  return _orig_rex_call(name, args)\n'
                f'end\n'
            )
            agents_copy.write_text(wrapper + orig_src)
        elif self._testMethodName == "test_agents_message_redesign_tiers_themes_stall_and_handoffs":
            steps_copy = self.home / "rexue_agents_steps.lua"
            src = steps_copy.read_text()
            src = src.replace("M.QUIET_SEC = 15", "M.QUIET_SEC = 1", 1)
            src = src.replace("M.STALL_FROZEN_SEC = 30", "M.STALL_FROZEN_SEC = 2", 1)
            src = src.replace("M.SILENT_BUCKET_SEC = 15", "M.SILENT_BUCKET_SEC = 1", 1)
            steps_copy.write_text(src)
        elif self._testMethodName == "test_agents_live_vt_size_refresh_without_event_and_cjk_left_crop":
            agents_copy = self.home / "rexue_agents.lua"
            orig_src = agents_copy.read_text()
            wrapper = (
                'local _orig_rex_on = rex.on\n'
                'rex.on = function(ev, fn)\n'
                '  if ev == "terminal.size_changed" then return end\n'
                '  return _orig_rex_on(ev, fn)\n'
                'end\n'
            )
            agents_copy.write_text(wrapper + orig_src)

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
        self.assertEqual({a["name"] for a in report["actions"]},
                         {"rexue_projects", "rexue_worktrees", "rexue_diff",
                          "rexue_agents", "rexue_agents_session", "rexue_agents_all", "rexue_notes",
                          "rexue_tasks", "rexue_studio"})
        studio = next(a for a in report["actions"] if a["name"] == "rexue_studio")
        self.assertEqual((studio["category"], studio["title"]), ("Rexue", "Rexue Studio"))
        notes = next(a for a in report["actions"] if a["name"] == "rexue_notes")
        self.assertEqual((notes["category"], notes["title"]), ("Rexue", "Notes"))
        tasks = next(a for a in report["actions"] if a["name"] == "rexue_tasks")
        self.assertEqual((tasks["category"], tasks["title"]), ("Rexue", "Tasks"))
        plugins = report.get("plugins") or []
        self.assertEqual({p["name"] for p in plugins}, {"rexue_diff", "rexue_agents", "rexue_notes", "rexue_tasks"})
        self.assertTrue(all(p.get("enabled") for p in plugins))
        self.settings.write_text('projects = []')
        self.invoke(action="projects", failure="No Git projects")
        self.settings.write_text('projects = ["not-absolute"]')
        self.invoke(action="projects", failure="absolute path")
        self.settings.write_text('projects = ["~/projects"]\nother = true')
        self.invoke(action="projects", failure="Expected projects")

    def test_studio_requires_agents_diff_and_tasks(self):
        config = self.home / "partial.lua"
        cases = (
            ("agents = true", False),
            ("diff = true", False),
            ("tasks = true", False),
            ("agents = true, diff = true", False),
            ("agents = true, tasks = true", False),
            ("diff = true, tasks = true", False),
            ("agents = true, diff = true, tasks = true", True),
        )
        for flags, enabled in cases:
            with self.subTest(flags=flags):
                config.write_text('local dir = rex.fs.script_dir()\n'
                                  f'dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml", {{ {flags} }})\n')
                report = json.loads(subprocess.check_output(
                    ["rex", "config", "check", config, "--json"], env=self.env))
                self.assertFalse(report.get("diagnostics"), report)
                actions = {a["name"] for a in report["actions"]}
                self.assertEqual("rexue_studio" in actions, enabled)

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

    def agents_layers(self, wid):
        return next(w["layers"] for w in self.snapshot()["windows"] if w["window_id"] == wid)

    def assert_agents_right_split(self, wid, anchor, panel):
        tiled, = self.agents_layers(wid)
        self.assertEqual(tiled["kind"], "tiled")
        split = tiled["layout"]["split"]
        self.assertEqual(split["direction"], "horizontal")
        self.assertEqual((split["before"]["block_id"], split["after"]["block_id"]), (anchor, panel))
        self.assertEqual(self.focus(), (wid, panel))

    def assert_agents_layers(self, wid, tiled_layout, *boards):
        tiled, *floats = self.agents_layers(wid)
        self.assertEqual(tiled["kind"], "tiled")
        self.assertEqual(tiled["layout"], tiled_layout)
        self.assertEqual(len(floats), len(boards))
        for layer, board in zip(floats, boards):
            self.assertEqual(layer["kind"], "floating")
            self.assertEqual(layer.get("state", "normal"), "normal")
            self.assertEqual(layer["layer_id"], board["layer_id"])
            self.assertEqual([b["block_id"] for b in layer["blocks"]], [board["block_id"]])
            self.assertEqual((board["session_id"], board["window_id"]), (self.sid, wid))
        if boards:
            self.assertEqual(self.focus(), (wid, boards[-1]["block_id"]))

    def agents_session_blocks(self):
        return self.rex("do", "-s", self.sid, "-e",
                        'return rex.call("session.list_blocks", { session_id = rex.session_id })')["blocks"]

    def agents_controllers(self):
        return [b["block_id"] for b in self.agents_session_blocks()
                if b["placement"] == "detached" and b["flavor"] == "rexue.agents.view"]

    def assert_agents_enter_closes(self, board, layout, sid, wid, target, controller=None):
        host = board["block_id"]
        panel = controller or host
        self.wait_agents(panel, lambda s: any(it["block_id"] == target for it in s["items"]))
        self.assertTrue(self.agent_call(panel, "select", {"block_id": target})["ok"])
        self.rex("send-key", "-b", host, "enter", raw=True)
        self.wait(lambda: {host, panel}.isdisjoint(b["block_id"] for b in self.agents_session_blocks()))
        self.assert_agents_layers(board["window_id"], layout)
        self.assertEqual(self.focus(sid), (wid, target))

    def test_studio_preserves_center_and_restores_proportions(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        wid, _ = self.focus()
        checkout = self.bucket / "dev"
        other = self.create("dev")
        self.invoke(action="diff", bid=other)
        other_wid, other_diff = self.focus()
        self.assertEqual(self.agent_call(other_diff, "info")["repo"], str(checkout))
        other_layout = self.agents_layers(other_wid)[0]["layout"]

        subdir = checkout / "nested"
        subdir.mkdir()
        self.rex("focus", self.bid, raw=True)
        bid = self.rex("split", "-s", self.sid, "-b", self.bid, "--split=below", "--ratio=35",
                       "-c", subdir)["block_ids"][0]
        self.ready(bid, subdir)
        self.assertEqual(self.focus(), (wid, bid))
        center = self.agents_layers(wid)[0]["layout"]

        # Compare the original subtree independently of its new bounding rectangle.
        def structure(node):
            if "block_id" in node:
                return node["block_id"]
            split = node["split"]
            return (split["split_id"], split["direction"], split["ratio"],
                    structure(split["before"]), structure(split["after"]))

        def apply_layout(autobalance=False):
            result = self.invoke(action="studio", bid=bid, autobalance=autobalance)
            if autobalance:
                self.assertEqual(result["balanced"], 3)
            self.assertEqual(self.focus(), (wid, bid))
            windows = {w["window_id"]: w for w in self.snapshot()["windows"]}
            self.assertEqual(set(windows), {wid, other_wid})
            self.assertEqual(windows[other_wid]["focused_block_id"], other_diff)
            self.assert_agents_layers(other_wid, other_layout)
            tiled, = windows[wid]["layers"]
            self.assertEqual(tiled["kind"], "tiled")
            outer = tiled["layout"]["split"]
            inner = outer["before"]["split"]
            sidebar = outer["after"]["split"]
            self.assertEqual((outer["direction"], outer["ratio"]), ("horizontal", 0.8))
            self.assertEqual((inner["direction"], inner["ratio"]), ("vertical", 0.15))
            self.assertEqual((sidebar["direction"], sidebar["ratio"]), ("vertical", 0.5))
            self.assertEqual(structure(inner["after"]), structure(center))
            agents, diff, tasks = inner["before"]["block_id"], sidebar["before"]["block_id"], sidebar["after"]["block_id"]
            labels = {b["block_id"]: b["label"] for b in tiled["blocks"]}
            self.assertEqual(labels[agents], "dev · Session")
            self.assertEqual(labels[tasks], "dev · Tasks")
            self.assertNotEqual(diff, other_diff)
            state = self.agent_call(agents, "refresh")
            self.assertEqual((state["scope"], state["session_id"]), ("session", self.sid))
            self.assertEqual(self.agent_call(diff, "info")["repo"], str(checkout))
            return agents, diff, tasks

        agents, diff, tasks = apply_layout(autobalance=True)
        for before, after, direction, ratio in (
            (agents, bid, "vertical", 0.5),
            (bid, diff, "horizontal", 0.5),
            (diff, tasks, "vertical", 0.3),
        ):
            self.rex("api", "call", "session.resize_pane", json.dumps({
                "session_id": self.sid, "direction": direction, "ratio": ratio,
                "before_block_id": before, "after_block_id": after,
            }), raw=True)
        resized = self.agents_layers(wid)[0]["layout"]["split"]
        self.assertEqual((resized["ratio"], resized["before"]["split"]["ratio"], resized["after"]["split"]["ratio"]),
                         (0.5, 0.5, 0.3))
        self.assertEqual(apply_layout(), (agents, diff, tasks))
        # Different checkout in the original subtree: only replace this tab's Diff, relabel Session & Tasks.
        self.rex("focus", self.bid, raw=True)
        changed = self.invoke(action="studio")["created"]["block_ids"]
        self.assertEqual(changed[0], agents)
        self.assertNotEqual(changed[1], diff)
        self.assertEqual(changed[2], tasks)
        self.assertEqual(self.agent_call(changed[1], "info")["repo"], str(self.main))
        tiled_after, = self.agents_layers(wid)
        labels_after = {b["block_id"]: b["label"] for b in tiled_after["blocks"]}
        self.assertEqual(labels_after[agents], "app · Session")
        self.assertEqual(labels_after[tasks], "app · Tasks")
        outer_after = tiled_after["layout"]["split"]
        self.assertEqual((outer_after["ratio"], outer_after["before"]["split"]["ratio"],
                          outer_after["after"]["split"]["ratio"]), (0.8, 0.15, 0.5))
        self.assertEqual(self.focus(), (wid, self.bid))
        self.assert_agents_layers(other_wid, other_layout)

    def test_studio_strip_wraps_scrolls_and_preserves_selection(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        wid, main = self.focus()
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        original = self.agents_layers(wid)[0]["layout"]
        self.agent_call(strip, "refresh")

        def screen(width, height):
            self.agent_call(strip, "resize", {"columns": width, "rows": height})
            text = self.agent_call(strip, "format", {"format": "text"})["content"]
            self.assertNotRegex(text, r"Message|Activity|Roster|Steps")
            self.assertLessEqual(len(text.splitlines()), height)
            return text

        empty = screen(64, 4)
        self.assertIn("Agents  Session · fixture", empty)
        self.assertIn("No running agents in this session", empty)
        cli = self.make_fake_cli("pi", "import time\ntime.sleep(60)\n")
        bids = [self.open_agent_pane(f"bee-{i}", cli)[1] for i in range(14)]
        self.rex("focus", strip, raw=True)
        state = self.wait_agents(strip, lambda s: len(s["items"]) == len(bids))
        self.assertEqual([it["block_id"] for it in state["items"]], bids)
        self.assertEqual(state["dev_main"], main)
        self.assertEqual(state["stats"]["vt_format_calls"], 0)
        self.agent_call(strip, "select", {"block_id": bids[0]})
        rows = screen(64, 10).splitlines()
        self.assertIn("♛ Session · fixture", rows[0])
        self.assertIn("14 unknown", rows[0])
        self.assertIn("pi·3", rows[1])
        self.assertIn("unknown", rows[2])
        self.assertIn("pi·4", rows[4])
        self.assertIn("pi·6", rows[4])
        self.assertIn("unknown", rows[5])
        self.assertIn("pi·7", rows[7])
        self.assertIn("pi·9", rows[7])
        self.assertIn("unknown", rows[8])
        self.assertTrue(rows[9].endswith("↓"))
        eight = screen(64, 8).splitlines()
        self.assertIn("♛ Session · fixture", eight[0])
        self.assertIn("14 unknown", eight[0])
        self.assertIn("pi·1", eight[5])
        self.assertIn("pi·6", eight[5])
        self.assertIn("1/14", eight[7])
        below = screen(64, 6).splitlines()
        self.assertIn("♛ Session · fixture", below[0])
        self.assertIn("14 unknown", below[0])
        self.assertTrue(below[2].startswith("›"))
        self.assertIn("unknown", below[4])
        self.assertIn("pi·1", below[5])
        self.assertIn("pi·6", below[5])
        self.assertNotIn("pi·7", below[5])

        # The summary isn't a hit target. Click the last label at the same column.
        x = below[5].index("pi·6")
        for y, target in ((0, bids[0]), (5, bids[5])):
            event = {"type": "mouse", "payload": {"action": "press", "button": "left", "x": x, "y": y}}
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": strip, "event": event,
            }), raw=True)
            self.assertEqual(self.agent_call(strip, "snapshot")["selected_id"], target)

        def press(key, number):
            self.rex("send-key", "-b", strip, key, raw=True)
            state = self.agent_call(strip, "snapshot")
            self.assertEqual(state["selected_id"], bids[number - 1])
            self.assertFalse(state.get("workspace_id"))
            self.assertEqual(self.focus(), (wid, strip))

        press("down", 12)
        press("up", 6)
        five = screen(64, 5).splitlines()
        self.assertIn("♛ Session · fixture", five[0])
        self.assertIn("14 unknown", five[0])
        self.assertIn("pi·6", five[1])
        self.assertIn("6/14", five[4])
        press("up", 3)
        short = screen(64, 4).splitlines()
        self.assertIn("♛ Session · fixture", short[0])
        self.assertIn("14 unknown", short[0])
        self.assertIn("pi·3", short[1])
        self.assertNotIn("pi·4", short[1])
        press("down", 6)
        scrolled = screen(64, 4).splitlines()
        self.assertEqual(scrolled[0], short[0])
        self.assertIn("pi·6", scrolled[1])
        press("left", 5)
        press("up", 2)
        press("left", 1)
        # With a pinned header the 112 x 6 strip fits two rows of four 18-col side cards.
        self.assertIn("pi·8", screen(112, 6))
        press("down", 5)
        press("down", 9)
        press("down", 13)
        press("right", 14)
        self.rex("api", "call", "session.set_label", json.dumps({
            "session_id": self.sid, "label": "花园",
        }), raw=True)
        self.wait(lambda: "Session · 花园" in screen(161, 5))
        one_line = screen(64, 1)
        self.assertIn("pi·14", one_line)
        self.assertNotIn("Session", one_line)
        for width, height in [(64, 3), (64, 2), (96, 6), (144, 8), (192, 9)]:
            text = screen(width, height)
            self.assertIn("Session · 花园", text)
            self.assertIn("pi·14", text)
            self.assertIn("›", text)
        self.rex("block", "close", bids[0], raw=True)
        state = self.wait_agents(strip, lambda s: len(s["items"]) == 13)
        self.assertEqual(state["selected_id"], bids[-1])
        self.assertEqual(state["stats"]["vt_format_calls"], 0)
        self.assert_agents_layers(wid, original)
        self.assertEqual(self.focus(), (wid, strip))
        self.assertFalse(self.server_warn_errors())

    def test_studio_strip_shows_agent_states(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        specs = [
            ("pi", "working", None),
            ("codex", "done", None),
            ("claude", "idle", None),
            ("agy", "blocked", "permission"),
            ("opencode", "error", None),
        ]
        bids = []
        for idx, (agent, st, kind) in enumerate(specs):
            osc = self.osc7501(st, kind=kind, app=agent)
            cli = self.make_fake_cli(agent, f"import time\nprint('{osc}', flush=True)\ntime.sleep(60)\n")
            bids.append(self.open_agent_pane(f"state-{idx}", cli)[1])
        strip, _, _ = self.invoke(action="studio")["created"]["block_ids"]
        expected = [(bids[i], specs[i][1]) for i in range(len(specs))]
        self.wait_agents(
            strip,
            lambda s: [(it["block_id"], it["state"]) for it in s["items"]] == expected,
        )

        def screen(width, height):
            self.agent_call(strip, "resize", {"columns": width, "rows": height})
            return self.agent_call(strip, "format", {"format": "text"})["content"]

        self.agent_call(strip, "select", {"block_id": bids[0]})
        narrow = screen(24, 4).splitlines()
        self.assertIn("♛ fixture", narrow[0])
        self.assertIn("2! 1● 1✓ 1○", narrow[0])
        self.assertIn("pi", narrow[1])
        self.assertIn("working", narrow[2])
        # Leave breathing room before the overflow arrow on the rightmost 18-col side card.
        self.assertTrue(screen(72, 4).splitlines()[3].endswith("permiss… ↓"))
        # Tall narrow strips keep the one-line summary directly above the list.
        tall_narrow = screen(68, 12).splitlines()
        self.assertIn("♛ Session · fixture", tall_narrow[0])
        self.assertIn("2 need action · 1 working · 1 done · 1 idle", tall_narrow[0])
        self.assertTrue(tall_narrow[1].strip())
        self.assertIn("working", tall_narrow[4])
        self.assertIn("pi", tall_narrow[5])
        self.assertIn("1/5", tall_narrow[11])

        # below mode: 161 x 5 -> div=52, left=53, w=108, cols=10, rows=5, width=10
        below = screen(161, 5).splitlines()
        for agent, st, _ in specs:
            self.assertIn(st, below[3])
            self.assertIn(agent, below[4])

        # side mode (width=19): 144 x 4 -> div=48, left=49, w=95, cols=5, rows=3, width=19
        side19 = screen(144, 4).splitlines()
        for agent, st, _ in specs:
            self.assertIn(agent, side19[0])
            self.assertIn(st, side19[1])
        self.assertIn("permission", side19[2])

        # side mode (width=18): 112 x 3 -> div=37, left=38, w=74, cols=4, rows=3, width=18
        side18 = screen(112, 3).splitlines()
        for agent, st, _ in specs[:4]:
            self.assertIn(agent, side18[0])
            self.assertIn(st, side18[1])
        self.assertIn("permissi…", side18[2])

        # text mode: 144 x 2 -> left=48, w=96, cols=5, rows=1, width=19
        text_mode = screen(144, 2)
        for agent, st, _ in specs:
            self.assertIn(agent, text_mode)
            self.assertIn(st, text_mode)

        self.assertFalse(self.server_warn_errors())

    def exercise_dev_workspace(self, kitty):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        wid, main = self.focus()
        if kitty:
            self.install_test_bees()
        agents = []
        for name in ("pi", "codex"):
            body = (f"import sys\nprint('hello {name}', flush=True)\n"
                    f"for line in sys.stdin: print('{name} got ' + line, flush=True)\n")
            agents.append(self.open_agent_pane("same name", self.make_fake_cli(name, body)))
        self.rex("focus", main, raw=True)
        other_tabs = [self.agents_layers(tab) for tab, _ in agents]
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.assertEqual(self.focus(), (wid, main))
        tiled, = self.agents_layers(wid)
        labels = {b["block_id"]: b["label"] for b in tiled["blocks"]}
        self.assertEqual(labels[strip], "app · Session")
        self.assertEqual(labels[tasks], "app · Tasks")
        ctrl = strip
        if kitty:
            self.wait(lambda: len(self.agents_controllers()) == 1)
            ctrl, = self.agents_controllers()
        self.wait_agents(ctrl, lambda s: len(s["items"]) == 2)

        def resize_strip(width, height):
            self.agent_call(strip, "resize", {"columns": width, "rows": height})
            if kitty:
                self.wait(lambda: self.agent_call(ctrl, "snapshot")["height"] == height)
                images = self.agent_call(ctrl, "image_frame")["images"]
                return [(i["agent"], i["x"], i["y"], i["cols"], i["rows"]) for i in images]

        compact = resize_strip(64, 4)
        if kitty:
            self.assertEqual(compact, [("pi", 2, 2, 6, 3), ("codex", 23, 2, 6, 3)])
            self.assertEqual(resize_strip(64, 6),
                             [("pi", 3, 2, 6, 3), ("codex", 13, 2, 6, 3)])
            self.assertEqual(resize_strip(64, 12),
                             [("pi", 3, 2, 6, 3), ("codex", 13, 2, 6, 3)])
            self.assertEqual(resize_strip(161, 5),
                             [("queen", 1, 1, 10, 5), ("pi", 56, 1, 6, 3), ("codex", 66, 1, 6, 3)])
            self.assertIn("Agents  Session · fixture  [live]",
                          self.agent_call(ctrl, "format", {"format": "text"})["content"])
        self.rex("focus", strip, raw=True)
        self.agent_call(ctrl, "select", {"block_id": agents[0][1]})
        self.rex("send-key", "-b", strip, "enter", raw=True)
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        base, overlay = self.agents_layers(wid)
        self.assertEqual(base["layout"], tiled["layout"])
        self.assertEqual(overlay["bounds"], [0, 0.15, 0.8, 0.85])
        panel = overlay["layout"]["block_id"]
        self.assertEqual(self.focus(), (wid, panel))
        self.agent_call(panel, "resize", {"columns": 64, "rows": 20})

        def visible():
            return self.agent_call(panel, "format", {"format": "text"})["content"]

        self.wait(lambda: "hello pi" in visible())
        self.rex("send", "--submit", "-b", panel, "first", raw=True)
        self.wait(lambda: "pi got first" in visible())
        self.rex("send-key", "-b", panel, "ctrl+]", raw=True)
        self.assertEqual(self.focus(), (wid, strip))
        self.rex("send-key", "-b", strip, "right", raw=True)
        self.wait(lambda: self.agent_call(ctrl, "snapshot")["selected_id"] == agents[1][1])
        self.assertIn("pi got first", visible())
        self.assertEqual(self.focus(), (wid, strip))
        self.rex("send-key", "-b", strip, "enter", raw=True)
        self.wait(lambda: "hello codex" in visible())
        self.assertNotIn("pi got first", visible())
        self.assertEqual(self.focus(), (wid, panel))
        self.rex("send", "--submit", "-b", panel, "second", raw=True)
        self.wait(lambda: "codex got second" in visible())
        self.assertNotIn("second", self.rex("capture", "-b", agents[0][1], "--trim", raw=True))
        # Default "auto" adapts TrueColor NIGHTWIRE <-> Daylight Cyber live; "ansi" inherits zero-RGB ANSI.
        rgb_re = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
        light_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;[1-6]m")
        dark_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;(?:9|10|11|12|13|14)m")
        self.assertEqual(self.agent_call(ctrl, "snapshot")["scheme"], "auto")
        self.assertEqual(self.agent_call(panel, "snapshot")["scheme"], "auto")
        for scheme, expected_bg in (("light", "48;2;247;249;253"), ("dark", "48;2;7;9;15")):
            if kitty:
                osc = "\x1b[?997;2n" if scheme == "light" else "\x1b[?997;1n"
                self.rex("api", "call", "block.method", json.dumps({
                    "session_id": self.sid, "block_id": strip, "method": "write", "args": {"data": osc},
                }), raw=True)
            else:
                self.agent_call(ctrl, "set_theme", {"scheme": scheme})
                self.agent_call(ctrl, "refresh")
            self.wait(lambda: expected_bg in self.agent_call(ctrl, "format", {"format": "vt"})["content"])
            self.agent_call(panel, "set_theme", {"scheme": scheme})
            self.agent_call(panel, "refresh")
            expected_dock_bg = "48;2;228;236;247" if scheme == "light" else "48;2;16;22;38"
            self.wait(lambda: expected_dock_bg in self.agent_call(panel, "format", {"format": "vt"})["content"].splitlines()[-1])
        self.agent_call(ctrl, "set_scheme", {"scheme": "ansi"})
        self.assertEqual(self.agent_call(panel, "snapshot")["scheme"], "ansi")
        strip_vts, bar_vts = {}, {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            if kitty:
                osc = "\x1b[?997;2n" if scheme == "light" else "\x1b[?997;1n"
                self.rex("api", "call", "block.method", json.dumps({
                    "session_id": self.sid, "block_id": strip, "method": "write", "args": {"data": osc},
                }), raw=True)
            else:
                self.agent_call(ctrl, "set_theme", {"scheme": scheme})
                self.agent_call(ctrl, "refresh")
            self.wait(lambda: ansi_re.search(self.agent_call(ctrl, "format", {"format": "vt"})["content"]) is not None)
            svt = self.agent_call(ctrl, "format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(svt), f"RGB leaked in {scheme} Dev strip:\n{svt!r}")
            self.assertIsNotNone(ansi_re.search(svt), f"missing ANSI palette in {scheme} Dev strip:\n{svt!r}")
            strip_vts[scheme] = svt
            self.agent_call(panel, "set_theme", {"scheme": scheme})
            self.agent_call(panel, "refresh")
            self.wait(lambda: ansi_re.search(self.agent_call(panel, "format", {"format": "vt"})["content"].splitlines()[-1]) is not None)
            bvt = self.agent_call(panel, "format", {"format": "vt"})["content"].splitlines()[-1]
            self.assertIsNone(rgb_re.search(bvt), f"RGB leaked in {scheme} Dev view bar:\n{bvt!r}")
            self.assertIsNotNone(ansi_re.search(bvt), f"missing ANSI palette in {scheme} Dev view bar:\n{bvt!r}")
            bar_vts[scheme] = bvt
        self.assertNotEqual(strip_vts["light"], strip_vts["dark"])
        self.assertNotEqual(bar_vts["light"], bar_vts["dark"])
        self.assertEqual(other_tabs, [self.agents_layers(tab) for tab, _ in agents])
        self.assert_agents_layers(wid, tiled["layout"], {"layer_id": overlay["layer_id"], "block_id": panel,
                                                      "session_id": self.sid, "window_id": wid})
        # Re-running from the overlay restores the original terminal, even after config reload.
        self.rex("config", "reload")
        result = self.invoke(action="studio", bid=panel)["created"]
        self.assertEqual(result["block_ids"], [strip, diff, tasks])
        self.assertEqual(self.focus(), (wid, main))
        self.assert_agents_layers(wid, tiled["layout"])
        self.assertFalse(self.server_warn_errors())

    def test_studio_interactive_workspace(self):
        self.exercise_dev_workspace(False)

    def test_studio_kitty_interactive_workspace(self):
        self.exercise_dev_workspace(True)

    def test_studio_exit_never_retargets_input_and_escape_restores_splits(self):
        self.wait_for_plugin("rexue.agents.view")
        self.wait_for_diff_plugin()
        self.wait_for_plugin("com.rexue.tasks.view")
        wid, main = self.focus()
        sibling = self.rex("split", "-s", self.sid, "-b", main, "--split=right", "--ratio=35",
                           "-c", self.main)["block_ids"][0]
        self.ready(sibling, self.main)
        cli = self.make_fake_cli("pi", "import time\nprint('alive', flush=True)\ntime.sleep(60)\n")
        _, first = self.open_agent_pane("one", cli)
        _, second = self.open_agent_pane("two", cli)
        self.rex("focus", main, raw=True)
        strip, _, _ = self.invoke(action="studio")["created"]["block_ids"]
        tiled = self.agents_layers(wid)[0]["layout"]
        self.wait_agents(strip, lambda s: len(s["items"]) == 2)
        panel = self.agent_call(strip, "jump", {"block_id": first})["block_id"]
        self.agent_call(panel, "resize", {"columns": 64, "rows": 20})
        self.wait(lambda: "alive" in self.agent_call(panel, "format", {"format": "text"})["content"])
        self.rex("block", "close", first, raw=True)
        self.assertFalse(self.agent_call(panel, "interact_write", {"data": "wrong"})["ok"])
        self.wait(lambda: not self.agent_call(panel, "snapshot")["interact"])
        self.wait(lambda: "alive" not in self.agent_call(panel, "format", {"format": "text"})["content"])
        self.assertNotIn("wrong", self.rex("capture", "-b", second, "--trim", raw=True))
        self.rex("send-key", "-b", panel, "ctrl+]", raw=True)
        self.assertEqual(self.focus(), (wid, strip))
        self.rex("send-key", "-b", strip, "escape", raw=True)
        self.assertEqual(self.focus(), (wid, main))
        self.assert_agents_layers(wid, tiled)
        panel = self.agent_call(strip, "jump", {"block_id": second})["block_id"]
        self.assertEqual(self.focus(), (wid, panel))
        self.rex("block", "close", strip, raw=True)
        self.wait(lambda: len(self.agents_layers(wid)) == 1)
        self.assertIn("alive", self.rex("capture", "-b", second, "--trim", raw=True))

    def test_studio_non_git_leaves_layout_unchanged(self):
        tab = self.rex("window", "new", "plain", "-s", self.sid, "-c", self.home)
        bid = tab["block_ids"][0]
        self.ready(bid, self.home)
        layout = self.agents_layers(tab["window_id"])[0]["layout"]
        self.invoke(action="studio", bid=bid, failure="git repository")
        self.assertEqual(self.focus(), (tab["window_id"], bid))
        self.assert_agents_layers(tab["window_id"], layout)

    def test_agents_all_enter_preserves_other_panes_in_the_float(self):
        wid, bid = self.focus()
        cli = self.make_fake_cli("pi", "import time\ntime.sleep(60)\n")
        target = self.rex("split", "-s", self.sid, "-b", bid, "--shell=none", "--", cli)["block_ids"][0]
        board = self.invoke(action="agents_all", bid=bid)["created"]
        host = board["block_id"]
        sibling = self.rex("split", "-s", self.sid, "-b", host, "--focus=false")["block_ids"][0]
        self.wait_agents(host, lambda s: s.get("selected_id") == target)
        self.rex("send-key", "-b", host, "enter", raw=True)
        self.wait(lambda: all(b["block_id"] != host for b in self.agents_session_blocks()))
        self.assertEqual(self.focus(), (wid, target))
        _, layer = self.agents_layers(wid)
        self.assertEqual((layer["layer_id"], layer["layout"]["block_id"]), (board["layer_id"], sibling))

    def test_agents_tab_session_all_scopes_and_repeat_open(self):
        orig_win, orig_bid = self.focus()
        # Default Agents command scopes to the current tab and always opens a new pane.
        first = self.invoke(action="agents", bid=orig_bid)["created"]
        self.assertFalse(first["reused"])
        self.assertEqual(first["scope"], "tab")
        self.assertEqual(first["session_id"], self.sid)
        self.assertEqual(first["window_id"], orig_win)
        tab1_panel = first["block_id"]
        self.agent_call(tab1_panel, "resize", {"columns": 100, "rows": 24})
        self.assertEqual(len(self.snapshot()["windows"]), 1)
        self.assert_agents_right_split(orig_win, orig_bid, tab1_panel)
        snap_empty = self.wait_agents(tab1_panel, lambda s: s["counts"]["total"] == 0)
        self.assertEqual(snap_empty["scope"], "tab")
        self.assertEqual(snap_empty["window_id"], orig_win)
        cap_empty = self.rex("capture", "-s", self.sid, "-b", tab1_panel, "--trim", raw=True)
        self.assertIn("Tab", cap_empty)
        self.assertIn("No running agents in this tab", cap_empty)

        # Repeating Agents in the same tab opens another independent pane instead of reusing.
        second = self.invoke(action="agents", bid=orig_bid)["created"]
        self.assertFalse(second["reused"])
        self.assertEqual(second["scope"], "tab")
        self.assertEqual(second["window_id"], orig_win)
        self.assertNotEqual(second["block_id"], tab1_panel)
        wins = self.snapshot()["windows"]
        self.assertEqual(len(wins[0]["layers"][0]["blocks"]), 3)
        self.rex("block", "close", "-s", self.sid, second["block_id"], raw=True)

        # Open three agents: pi in tab 1, agy in tab 2, codex in a second session.
        pi_status = self.osc7501("working", app="pi", msg="Tab1 work")
        pi_cli = self.make_fake_cli("pi", f"import time\nprint('{pi_status}', flush=True)\ntime.sleep(60)\n")
        pi_bid = self.rex("split", "-s", self.sid, "-b", orig_bid, "-c", self.main)["block_ids"][0]
        self.rex("send", "--submit", "-b", pi_bid, f"exec {pi_cli}", raw=True)

        agy_status = self.osc7501("error", app="antigravity", msg="Tab2 error")
        agy_cli = self.make_fake_cli("agy", f"import time\nprint('{agy_status}', flush=True)\ntime.sleep(60)\n")
        agy_win, agy_bid = self.open_agent_pane("tab2", agy_cli)

        other = self.rex("new", "other-sess", "-c", self.main)
        sid2 = other["session_id"]
        other_win, codex_bid = self.focus(sid2)
        codex_status = self.osc7501("done", app="codex", msg="Other session done")
        codex_cli = self.make_fake_cli("codex", f"import time\nprint('{codex_status}', flush=True)\ntime.sleep(60)\n")
        self.rex("send", "--submit", "-b", codex_bid, f"exec {codex_cli}", raw=True)

        # Tab 1's pane ONLY sees pi.
        snap_t1 = self.wait_agents(tab1_panel, lambda s: [it["block_id"] for it in s["items"]] == [pi_bid])
        self.assertEqual(snap_t1["items"][0]["agent"], "pi")
        # Wait until agy and codex are also reporting L1 before asserting exclusion.
        tab2_panel_res = self.invoke(action="agents", bid=agy_bid)["created"]
        self.assertFalse(tab2_panel_res["reused"])
        self.assertEqual(tab2_panel_res["scope"], "tab")
        self.assertEqual(tab2_panel_res["window_id"], agy_win)
        tab2_panel = tab2_panel_res["block_id"]
        self.assertNotEqual(tab2_panel, tab1_panel)
        snap_t2 = self.wait_agents(tab2_panel, lambda s: [it["block_id"] for it in s["items"]] == [agy_bid])
        self.assertEqual(snap_t2["items"][0]["agent"], "agy")
        self.assertEqual([it["block_id"] for it in self.agent_call(tab1_panel, "refresh")["items"]], [pi_bid])

        # Session scope sees both pi and agy (not codex) and allows repeat opens.
        sess1 = self.invoke(action="agents_session", bid=orig_bid)["created"]
        self.assertFalse(sess1["reused"])
        self.assertEqual(sess1["scope"], "session")
        sess_p1 = sess1["block_id"]
        self.agent_call(sess_p1, "resize", {"columns": 100, "rows": 24})
        snap_s1 = self.wait_agents(sess_p1, lambda s: {it["block_id"] for it in s["items"]} == {pi_bid, agy_bid})
        self.assertNotIn(codex_bid, {it["block_id"] for it in snap_s1["items"]})
        cap_s1 = self.rex("capture", "-s", self.sid, "-b", sess_p1, "--trim", raw=True)
        self.assertIn("Session", cap_s1)

        sess2 = self.invoke(action="agents_session", bid=agy_bid)["created"]
        self.assertFalse(sess2["reused"])
        self.assertEqual(sess2["scope"], "session")
        self.assertNotEqual(sess2["block_id"], sess_p1)
        self.rex("block", "close", "-s", self.sid, sess2["block_id"], raw=True)

        # Invoke from tab 1 while tab 2 is active. All must float above tab 1's existing splits.
        self.rex("focus", agy_bid, raw=True)
        self.assertEqual(self.focus(), (agy_win, agy_bid))
        tiled, = self.agents_layers(orig_win)
        self.assertIn(sess_p1, [b["block_id"] for b in tiled["blocks"]])
        all1 = self.invoke(action="agents_all", bid=orig_bid)["created"]
        self.assert_agents_layers(orig_win, tiled["layout"], all1)
        self.assertFalse(all1["reused"])
        self.assertEqual(all1["scope"], "all")
        all_p1 = all1["block_id"]
        self.agent_call(all_p1, "resize", {"columns": 100, "rows": 30})
        snap_a1 = self.wait_agents(all_p1, lambda s: {it["block_id"] for it in s["items"]} == {pi_bid, agy_bid, codex_bid})
        codex_item = next(it for it in snap_a1["items"] if it["block_id"] == codex_bid)
        self.assertEqual(codex_item["session_id"], sid2)
        self.assertEqual(codex_item["session_label"], "other-sess")
        self.agent_call(all_p1, "select", {"block_id": codex_bid})
        cap_a1 = self.rex("capture", "-s", self.sid, "-b", all_p1, "--trim", raw=True)
        self.assertIn("All sessions", cap_a1)
        self.assertIn("other-sess", cap_a1)
        self.agent_call(all_p1, "toggle_detail")
        cap_a1_det = self.rex("capture", "-s", self.sid, "-b", all_p1, "--trim", raw=True)
        self.assertIn(sid2, cap_a1_det)

        all2 = self.invoke(action="agents_all", bid=orig_bid)["created"]
        self.assertFalse(all2["reused"])
        self.assertEqual(all2["scope"], "all")
        self.assertNotEqual(all2["block_id"], all_p1)
        self.assertNotEqual(all2["layer_id"], all1["layer_id"])
        self.assert_agents_layers(orig_win, tiled["layout"], all1, all2)
        self.rex("send-key", "-b", all2["block_id"], "q", raw=True)
        self.wait(lambda: len(self.agents_layers(orig_win)) == 2)
        gone = self.agent_call(all_p1, "jump", {"block_id": all2["block_id"]})
        self.assertFalse(gone["ok"])
        self.assertEqual(gone["reason"], "pane_closed")
        self.assert_agents_layers(orig_win, tiled["layout"], all1)

        # A direct jump focuses the target but leaves the board open.
        sibling = self.rex("split", "-s", sid2, "-b", codex_bid, "-c", self.main)["block_ids"][0]
        self.assertEqual(self.focus(sid2), (other_win, sibling))
        jmp = self.agent_call(all_p1, "jump", {"block_id": codex_bid})
        self.assertTrue(jmp["ok"])
        self.assertEqual(jmp["session_id"], sid2)
        self.assertEqual(jmp["window_id"], other_win)
        self.assertEqual(self.focus(sid2), (other_win, codex_bid))
        self.assert_agents_layers(orig_win, tiled["layout"], all1)

        self.assert_agents_enter_closes(all1, tiled["layout"], self.sid, orig_win, pi_bid)

        # Verify tab 1's pane still excludes agy and codex after all agents are live.
        self.assertEqual([it["block_id"] for it in self.agent_call(tab1_panel, "refresh")["items"]], [pi_bid])
        self.rex("focus", tab2_panel, raw=True)
        board = self.invoke(action="agents_all", bid=orig_bid)["created"]
        self.assert_agents_enter_closes(board, tiled["layout"], self.sid, agy_win, agy_bid)

        # A retained error gives Enter a closed target. Retry from the same board.
        self.rex("focus", sibling, raw=True)
        board = self.invoke(action="agents_all", bid=orig_bid)["created"]
        host = board["block_id"]
        self.wait_agents(host, lambda s: any(it["block_id"] == agy_bid and it["state"] == "error" for it in s["items"]))
        self.rex("block", "close", "-s", self.sid, agy_bid, raw=True)
        self.wait_agents(host, lambda s: any(it["block_id"] == agy_bid and it["exited"] for it in s["items"]))
        self.assertTrue(self.agent_call(host, "select", {"block_id": agy_bid})["ok"])
        self.rex("send-key", "-b", host, "enter", raw=True)
        self.wait(lambda: "Pane closed" in self.rex("capture", "-b", host, "--trim", raw=True))
        self.assert_agents_layers(orig_win, tiled["layout"], board)
        self.assert_agents_enter_closes(board, tiled["layout"], sid2, other_win, codex_bid)

        # Fallback to new_window when no block_id is given.
        fallback = self.invoke(action="agents", no_block=True)["created"]
        self.assertFalse(fallback["reused"])
        self.assertEqual(fallback["scope"], "tab")
        self.assertNotIn(fallback["window_id"], (orig_win, agy_win))
        self.assertEqual(self.server_warn_errors(), [])

    def install_test_bees(self, suffix=""):
        # Only this private server gets the image pack. Each pose uses one amber RGBA pixel.
        png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4v1vlPwAHeQLer/c4+QAAAABJRU5ErkJggg=="
        names = ("queen", "pi", "agy", "codex", "claude", "opencode", "grok")
        (self.home / "rexue_bees.json").write_text(json.dumps({name: [png + suffix] * 5 for name in names}))

    def test_agents_kitty_terminal(self):
        self.install_test_bees()

        def member(name, app, state, message):
            status = self.osc7501(state, app=app, msg=message)
            body = f"import time\nprint('{status}', flush=True)\ntime.sleep(60)\n"
            return self.open_agent_pane(name + "-tab", self.make_fake_cli(name, body))

        # An ordinary shell with the same label must never interfere.
        self.rex("block", "rename", "-s", self.sid, self.bid, "Agents", raw=True)
        _, pi_bid = member("pi", "pi", "working", "Editing notes")
        panel = self.invoke(action="agents", bid=pi_bid)["created"]
        self.assertFalse(panel["reused"])
        self.assertEqual(panel["scope"], "tab")
        self.assertEqual(panel["session_id"], self.sid)
        wid, pbid = panel["window_id"], panel["block_id"]
        self.assertNotEqual(pbid, self.bid)
        self.assertEqual(self.focus(), (wid, pbid))

        def blocks():
            return {b["block_id"]: b for w in self.snapshot()["windows"]
                    for layer in w["layers"] for b in layer["blocks"]}

        block = blocks()[pbid]
        self.assertEqual(block["flavor"], "com.superlogical.terminal.shell")
        self.assertEqual(block["label"], "Agents")

        def wait_screen(bid, predicate):
            screen = ""

            def check():
                nonlocal screen
                screen = self.rex("capture", "-s", self.sid, "-b", bid, "--trim", raw=True)
                return predicate(screen)

            try:
                self.wait(check)
            except AssertionError as error:
                self.fail(f"{error}\nLast Agents screen:\n{screen}")
            return screen

        def press(bid, key):
            self.rex("send-key", "-s", self.sid, "-b", bid, key, raw=True)

        screen = wait_screen(pbid, lambda s: "Editing notes" in s.partition("Message")[2])
        for text in ("Roster", "Activity", "Message", "pi"):
            self.assertIn(text, screen)
        self.assertNotIn(pi_bid, screen)

        controller, = self.agents_controllers()
        frame = self.agent_call(controller, "image_frame")
        self.assertEqual(frame["target"], pbid)
        bee, = [image for image in frame["images"] if image["agent"] == "pi"]
        self.assertEqual((bee["cols"], bee["rows"], bee["x"]), (6, 3, 3))
        # Kitty PNG footprint (x=3..8, y..y+2): in default "auto" TrueColor mode, PNGs sit on canvas bg
        # without reverse bleed-through; in "ansi" mode, PNG cells keep default bg (no styled bg or reverse).
        def check_png_cells(vt_lines, allow_canvas_bg):
            for row_idx in range(bee["y"] - 1, bee["y"] + bee["rows"] - 1):
                bee_vt_slice = vt_lines[row_idx]
                col, rev, bg = 1, False, False
                pos = 0
                while pos < len(bee_vt_slice):
                    if bee_vt_slice[pos] == "\x1b" and bee_vt_slice[pos + 1:pos + 2] == "[":
                        end = bee_vt_slice.find("m", pos)
                        if end != -1:
                            nums = [int(c) if c.isdigit() else 0 for c in bee_vt_slice[pos + 2:end].split(";") if c] or [0]
                            k = 0
                            while k < len(nums):
                                code = nums[k]
                                if code == 0:
                                    rev, bg = False, False
                                elif code == 7:
                                    rev = True
                                elif code == 27:
                                    rev = False
                                elif code == 49:
                                    bg = False
                                elif 40 <= code <= 47 or 100 <= code <= 107:
                                    bg = True
                                elif code == 38:
                                    k += 2 if (k + 1 < len(nums) and nums[k + 1] == 5) else 4
                                elif code == 48:
                                    bg = True
                                    k += 2 if (k + 1 < len(nums) and nums[k + 1] == 5) else 4
                                k += 1
                            pos = end + 1
                            continue
                    if bee["x"] <= col < bee["x"] + bee["cols"]:
                        self.assertEqual(bee_vt_slice[pos], " ", f"non-space in PNG cell ({col},{row_idx+1}): {bee_vt_slice!r}")
                        self.assertFalse(rev, f"reverse leaked onto PNG cell ({col},{row_idx+1}): {bee_vt_slice!r}")
                        if not allow_canvas_bg:
                            self.assertFalse(bg, f"styled bg leaked onto PNG cell in ansi ({col},{row_idx+1}): {bee_vt_slice!r}")
                    col += 1
                    pos += 1

        check_png_cells(self.agent_call(controller, "format", {"format": "vt"})["content"].splitlines(), allow_canvas_bg=True)
        self.agent_call(controller, "set_scheme", {"scheme": "ansi"})
        check_png_cells(self.agent_call(controller, "format", {"format": "vt"})["content"].splitlines(), allow_canvas_bg=False)
        self.agent_call(controller, "set_scheme", {"scheme": "auto"})
        self.assertNotIn("▗▖▘██▖", screen)
        self.wait(lambda: any(i["agent"] == "pi" and i["pose"] != bee["pose"]
                              for i in self.agent_call(controller, "image_frame")["images"]))
        press(pbid, "d")
        wait_screen(pbid, lambda s: pi_bid in s)
        press(pbid, "d")
        wait_screen(pbid, lambda s: pi_bid not in s and "Editing notes" in s)
        press(pbid, "enter")
        self.wait(lambda: self.focus() == (wid, pi_bid))

        # Opening Agents in a second tab creates a second independent Kitty pane & controller.
        agy_wid, agy_bid = member("agy", "antigravity", "idle", "Awaiting input")
        panel2 = self.invoke(action="agents", bid=agy_bid)["created"]
        self.assertFalse(panel2["reused"])
        self.assertEqual(panel2["scope"], "tab")
        pbid2 = panel2["block_id"]
        self.assertNotEqual(pbid2, pbid)
        self.assertEqual(panel2["window_id"], agy_wid)
        wait_screen(pbid2, lambda s: "Awaiting input" in s.partition("Message")[2])
        self.assertNotIn("pi", wait_screen(pbid2, lambda s: "agy" in s.partition("Activity")[0]).partition("Activity")[0])
        self.assertEqual(len(self.agents_controllers()), 2)
        press(pbid2, "q")
        self.wait(lambda: pbid2 not in blocks() and len(self.agents_controllers()) == 1)
        self.assertIn(pbid, blocks())

        # Session scope in Kitty mode sees both pi and agy, and closing cleans up its controller.
        sess_panel = self.invoke(action="agents_session", bid=agy_bid)["created"]
        self.assertFalse(sess_panel["reused"])
        self.assertEqual(sess_panel["scope"], "session")
        spbid = sess_panel["block_id"]
        self.assertEqual(blocks()[spbid]["label"], "Agents (Session)")
        screen = wait_screen(
            spbid,
            lambda s: "Activity" in s and "Message" in s
            and "agy" in s.partition("Activity")[0] and "pi" in s.partition("Activity")[0],
        )
        self.assertIn("Editing notes", screen.partition("Message")[2])
        press(spbid, "right")
        wait_screen(spbid, lambda s: "Awaiting input" in s.partition("Message")[2])
        press(spbid, "enter")
        self.wait(lambda: self.focus() == (agy_wid, agy_bid))
        # Repeat session scope opens another independent pane.
        sess_panel2 = self.invoke(action="agents_session", bid=agy_bid)["created"]
        self.assertFalse(sess_panel2["reused"])
        spbid2 = sess_panel2["block_id"]
        self.assertNotEqual(spbid2, spbid)
        wait_screen(spbid2, lambda s: "Editing notes" in s.partition("Message")[2])
        self.assertEqual(len(self.agents_controllers()), 3)
        press(spbid2, "q")
        press(spbid, "q")
        press(pbid, "q")
        self.wait(lambda: pbid not in blocks() and spbid not in blocks() and spbid2 not in blocks() and not self.agents_controllers())
        self.assertTrue({self.bid, pi_bid, agy_bid} <= blocks().keys())

        # Untrusted data must never enter an escape sequence. A malformed
        # image pack uses text, and closing the split releases the controller.
        self.install_test_bees(suffix="\x1b[31m")
        pbid = self.invoke(action="agents", bid=pi_bid)["created"]["block_id"]
        wait_screen(pbid, lambda s: "▗▖▘██▖" in s and "Editing notes" in s)
        controller, = self.agents_controllers()
        self.assertEqual(self.agent_call(controller, "image_frame")["images"], [])
        self.rex("api", "call", "block.close", json.dumps({"session_id": self.sid, "block_id": pbid}), raw=True)
        self.wait(lambda: not self.agents_controllers())

    def test_agents_enter_selects_the_app_tab_and_exact_pane(self):
        # A real terminal and detached controller with a stand-in for Rex.app.
        # Record the visible tab separately from the server's active window.
        self.install_test_bees()
        terminal = self.home / "rexue_agents_kitty.lua"
        terminal.write_text(r"""
local real_call, dir = rex.call, rex.fs.script_dir()
rex.call = function(name, args)
  if name == "client.list" then
    assert(args.session_id == rex.session_id)
    return {clients = {{client_id = "other"}, {client_id = "local-app"}}}
  elseif name == "client.perform" then
    assert(args.client_id == "local-app" and args.action == "session.select")
    assert(rex.fs.write(dir .. "/requested_sid", args.args.session_id))
    assert(rex.fs.write(dir .. "/requested", args.args.window_id))
    if rex.fs.exists(dir .. "/refuse") then return nil, "refused" end
    assert(rex.fs.write(dir .. "/visible", args.args.window_id))
    return {performed_by = args.client_id}
  end
  local result, err = real_call(name, args)
  if name == "session.list_blocks" then
    for _, b in ipairs(result.blocks) do
      b.owner = b.block_id == os.getenv("REX_BLOCK") and "local-app" or "other"
    end
  end
  return result, err
end
""" + terminal.read_text())
        status = self.osc7501("done", app="pi", msg="Ready to review")
        cli = self.make_fake_cli("pi", f"import time\nprint('{status}', flush=True)\ntime.sleep(60)\n")
        source_win, _ = self.focus()
        dest_win, dest = self.open_agent_pane("duplicate", cli)
        # The destination tab has another pane focused, and both tabs have the same label.
        sibling = self.rex("split", "-s", self.sid, "-b", dest, "-c", self.main)["block_ids"][0]
        self.assertEqual(self.focus(), (dest_win, sibling))
        self.rex("window", "rename", source_win, "duplicate", raw=True)
        board = self.invoke(action="agents_session", bid=self.bid)["created"]
        host = board["block_id"]
        self.assert_agents_right_split(source_win, self.bid, host)

        def screen():
            return self.rex("capture", "-b", host, "--trim", raw=True)

        self.wait(lambda: "Ready to review" in screen())
        requested_sid, requested, visible = self.home / "requested_sid", self.home / "requested", self.home / "visible"
        refused = self.home / "refuse"
        refused.touch()
        self.rex("send-key", "-b", host, "enter", raw=True)
        self.wait(lambda: requested.exists() or self.focus() == (dest_win, dest))
        self.assertTrue(requested.exists(), "Enter only changed the server focus, leaving the app on the board")
        self.assertEqual((requested_sid.read_text(), requested.read_text()), (self.sid, dest_win))
        self.assertFalse(visible.exists())
        self.wait(lambda: "Remote Control" in screen())
        self.assertIn("unread", screen())
        refused.unlink()
        for key in ("\r", "\n", "\x1bOM", "\x1b[13u", "\x1b[57414u"):
            self.rex("focus", host, raw=True)
            visible.unlink(missing_ok=True)
            self.agent_call(host, "write", {"data": key})
            self.wait(lambda: visible.exists() and self.focus() == (dest_win, dest))
            self.assertEqual(visible.read_text(), dest_win)
        self.wait(lambda: "unread" not in screen())
        self.rex("send-key", "-b", host, "q", raw=True)

        # Cross-session jump from Agents (All) sends destination session_id to client.perform
        # and keeps unread status until the client request succeeds.
        other = self.rex("new", "jump-target", "-c", self.main)
        sid2 = other["session_id"]
        win2, bid2 = self.focus(sid2)
        status2 = self.osc7501("done", app="codex", msg="Cross session ready")
        cli2 = self.make_fake_cli("codex", f"import time\nprint('{status2}', flush=True)\ntime.sleep(60)\n")
        self.rex("send", "--submit", "-b", bid2, f"exec {cli2}", raw=True)
        self.wait(lambda: self.agents_layers(source_win)[0]["layout"].get("block_id") == self.bid)
        self.rex("split", "-s", sid2, "-b", bid2, "-c", self.main)
        # Leave a sibling focused so closing alone cannot focus the local agent.
        self.rex("split", "-s", self.sid, "-b", self.bid, "-c", self.main)
        tiled, = self.agents_layers(source_win)

        def open_all():
            board = self.invoke(action="agents_all", bid=self.bid)["created"]
            self.assert_agents_layers(source_win, tiled["layout"], board)
            self.wait(self.agents_controllers)
            ctrl, = self.agents_controllers()
            self.assertEqual(self.agent_call(ctrl, "image_frame")["target"], board["block_id"])
            return board, ctrl

        all_board, ctrl = open_all()
        all_host = all_board["block_id"]

        def all_screen():
            return self.rex("capture", "-b", all_host, "--trim", raw=True)

        self.wait_agents(ctrl, lambda s: any(it["block_id"] == bid2 and it["unread"] for it in s["items"]))
        self.agent_call(ctrl, "select", {"block_id": bid2})
        self.wait(lambda: "Cross session ready" in all_screen())
        requested_sid.unlink(missing_ok=True)
        requested.unlink(missing_ok=True)
        visible.unlink(missing_ok=True)
        refused.touch()
        self.rex("send-key", "-b", all_host, "enter", raw=True)
        self.wait(lambda: requested.exists())
        self.assertEqual((requested_sid.read_text(), requested.read_text()), (sid2, win2))
        self.wait(lambda: "Cannot switch session" in all_screen())
        self.assertIn("unread", all_screen())
        self.assert_agents_layers(source_win, tiled["layout"], all_board)
        self.assertFalse(visible.exists())
        self.assertNotEqual(self.focus(sid2), (win2, bid2))
        refused.unlink()
        self.assert_agents_enter_closes(all_board, tiled["layout"], sid2, win2, bid2, ctrl)
        self.assertEqual((requested_sid.read_text(), visible.read_text()), (sid2, win2))

        self.rex("focus", sibling, raw=True)
        visible.unlink()
        board, ctrl = open_all()
        self.assert_agents_enter_closes(board, tiled["layout"], self.sid, dest_win, dest, ctrl)
        self.assertEqual((requested_sid.read_text(), visible.read_text()), (self.sid, dest_win))

        self.rex("send", "--submit", "-b", self.bid, f"exec {cli}", raw=True)
        board, ctrl = open_all()
        self.assert_agents_enter_closes(board, tiled["layout"], self.sid, source_win, self.bid, ctrl)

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

        panel = self.invoke(action="agents_session")["created"]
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

        # The process list can include Claude before its first OSC status arrives.
        snap = self.wait_agents(pbid, lambda s: len(s["items"]) == 6 and any(
            it["agent"] == "claude" and it["source"] == "L1" for it in s["items"]))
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

        panel = self.invoke(action="agents_session")["created"]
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
        panel = self.invoke(action="agents_session")["created"]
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

    def test_agents_directory_display(self):
        panel = self.invoke(action="agents_session")["created"]["block_id"]
        worktree = self.bucket / "agents-view"
        worktree.mkdir(parents=True)
        self.agent_call(panel, "resize", {"columns": 80, "rows": 30})
        for agent, cwd, message, expected in (
            ("pi", worktree, None, "~/.rex/worktrees/app/agents-view"),
            ("codex", self.main, "Editing notes", "~/projects/app"),
            ("grok", self.home, None, "~"),
            ("opencode", self.home.parent, "Running tests", str(self.home.parent)),
        ):
            status = self.osc7501("working", app=agent, msg=message)
            cli = self.make_fake_cli(agent, f"import time\nprint('{status}', flush=True)\ntime.sleep(60)\n")
            _, bid = self.open_agent_pane(agent, cli, cwd=cwd)
            snap = self.wait_agents(panel, lambda s: any(
                it["block_id"] == bid and it["source"] == "L1" for it in s["items"]))
            self.assertEqual(next(it["cwd"] for it in snap["items"] if it["block_id"] == bid), str(cwd))
            self.agent_call(panel, "select", {"block_id": bid})
            screen = self.rex("capture", "-b", panel, "--trim", raw=True)
            self.assertIn("  Directory · " + expected, screen.splitlines())

    def test_agents_layout_drawer_jump_and_teardown(self):
        panel = self.invoke(action="agents_session")["created"]
        pbid = panel["block_id"]

        s_blk = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QWxsb3cgZ2l0IHN0YXR1cz8=\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "ui1")
        wid_t, bid_t = self.open_agent_pane("agent-tab", s_blk)
        self.rex("window", "rename", wid_t, "renamed-agent", raw=True)
        self.wait_agents(pbid, lambda s: any(it["block_id"] == bid_t and it["window_label"] == "renamed-agent" for it in s["items"]))

        # Narrow split (<60 cols): compact hints and a single roster column.
        self.agent_call(pbid, "resize", {"columns": 45, "rows": 18})
        snap_n = self.agent_call(pbid, "refresh")
        self.assertEqual(snap_n["mode"], "narrow")
        cap_n = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("Agents", cap_n)
        self.assertIn("claude", cap_n)

        # A short board keeps the roster, selected message and optional details.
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
        panel = self.invoke(action="agents_session")["created"]
        pbid = panel["block_id"]
        self.agent_call(pbid, "resize", {"columns": 120, "rows": 47})

        # The header queen occupies 12 columns and six rows.
        snap_empty = self.wait_agents(pbid, lambda s: s["counts"]["total"] == 0)
        self.assertFalse(snap_empty["animating"])
        self.assertEqual(snap_empty["anim_frame"], 0)
        cap_empty = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("No running agents in this session", cap_empty)
        queen = [ln[:12].ljust(12) for ln in cap_empty.splitlines()[:6]]
        self.assertEqual(len(queen), 6)
        self.assertTrue(all(re.search("[▀▄█]", row) for row in queen))
        self.assertEqual(queen[3][-1], "█")
        self.assertIn("Agents", cap_empty.splitlines()[2][14:])

        self.agent_call(pbid, "resize", {"columns": 50, "rows": 6})
        short = self.rex("capture", "-b", pbid, "--trim", raw=True)
        self.assertIn("No running agents in this session", short)
        self.assertNotRegex(short, "[▀▄█]")
        self.agent_call(pbid, "resize", {"columns": 120, "rows": 47})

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

        # Add blocked, error, working to start the animation and fill five cards.
        wid_blk, _ = self.open_agent_pane("blk", self.make_fake_cli("claude", emitter("blocked", "Allow bash?", "permission", "claude-code"), "bee3"))
        wid_err, _ = self.open_agent_pane("err", self.make_fake_cli("agy", emitter("error", "Boom", app="antigravity"), "bee4"))
        wid_wrk, _ = self.open_agent_pane("wrk", self.make_fake_cli("codex", emitter("working", "Running", app="codex"), "bee5"))
        snap_all = self.wait_agents(pbid, lambda s: len(s["items"]) == 5 and all(it["source"] == "L1" for it in s["items"]))
        self.assertTrue(snap_all["animating"])
        frames = {snap_all["anim_frame"]}

        # A 120-column board fits four 30-column cards and wraps the fifth.
        def capture():
            return self.rex("capture", "-b", pbid, "--trim", raw=True).splitlines()

        def cards():
            lines = capture()
            top = next(i for i, line in enumerate(lines) if line.startswith("Roster")) + 1
            self.assertIn("5 members", lines[top - 1])
            self.assertTrue(any(line.startswith("Activity") for line in lines))
            self.assertTrue(any(line.startswith("Message") for line in lines))
            result = {}
            for i, name in enumerate(("claude", "agy", "codex", "pi", "opencode")):
                x, y = i % 4 * 30, top + i // 4 * 4
                expected_hdr = f" {name} " if lines[y][x] == "┏" else name
                self.assertTrue(lines[y][x + 9:].startswith(expected_hdr), lines[y])
                # Exclude the marker, label and state so text cannot fake the animation.
                result[name] = tuple(line[x + 2:x + 8] for line in lines[y:y + 3])
            return result

        poses = cards()
        self.assertEqual(poses["claude"], poses["codex"])
        self.assertEqual(poses["codex"][1], "▗▖▘██▖")
        self.assertEqual(poses["agy"][1], "▝▘▖██▘")
        self.assertTrue(poses["opencode"][0].startswith("z"))
        self.assertEqual(len(set(poses.values())), 4)

        def wings_moved():
            # A plugin call flushes pending redraws on the private server.
            frames.add(self.agent_call(pbid, "snapshot")["anim_frame"])
            current = cards()
            for name in ("claude", "codex"):
                self.assertEqual(current[name][1:], poses[name][1:])
            for name in ("opencode", "pi", "agy"):
                self.assertEqual(current[name], poses[name])
            return frames == {0, 1} and all(current[name][0] != poses[name][0] for name in ("claude", "codex"))

        self.wait(wings_moved)

        ids = [it["block_id"] for it in snap_all["items"]]
        self.agent_call(pbid, "select", {"block_id": ids[0]})
        # Card widths change at 28-column multiples. The bee stays six cells wide.
        for width, columns in ((120, 4), (84, 3), (83, 2), (62, 2), (56, 2), (55, 1), (28, 1)):
            self.agent_call(pbid, "resize", {"columns": width, "rows": 35})
            lines = capture()
            top = next(i for i, ln in enumerate(lines) if ln.startswith("Roster")) + 1
            self.assertTrue(lines[top].startswith("┏"), lines[top])
            self.assertTrue(lines[top + 1].startswith("┃"), lines[top + 1])
            self.assertTrue(lines[top + 2].startswith("┗"), lines[top + 2])
            self.assertEqual(lines[top + 1][2:8], poses["claude"][1])
            self.assertTrue(lines[top][9:].startswith(" claude "))
            if columns > 1:
                self.assertTrue(lines[top][width // columns + 9:].startswith("agy"))
            else:
                self.assertNotIn("agy", lines[top])

        self.agent_call(pbid, "resize", {"columns": 62, "rows": 35})
        rgb_re = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
        light_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;[1-6]m")
        dark_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;(?:9|10|11|12|13|14)m")
        rev_re = re.compile(r"\x1b\[[0-9;]*7(?:;|m)")
        # Default "auto" adapts TrueColor NIGHTWIRE <-> Daylight Cyber; "ansi" inherits zero-RGB ANSI.
        self.assertEqual(self.agent_call(pbid, "snapshot")["scheme"], "auto")
        self.agent_call(pbid, "set_theme", {"scheme": "dark"})
        self.assertIn("48;2;7;9;15", self.agent_call(pbid, "format", {"format": "vt"})["content"])
        self.agent_call(pbid, "set_theme", {"scheme": "light"})
        self.assertIn("48;2;247;249;253", self.agent_call(pbid, "format", {"format": "vt"})["content"])
        self.agent_call(pbid, "set_scheme", {"scheme": "ansi"})
        vts = {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            self.agent_call(pbid, "set_theme", {"scheme": scheme})
            self.agent_call(pbid, "refresh")
            vt = self.agent_call(pbid, "format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(vt), f"RGB leaked in {scheme} board:\n{vt!r}")
            self.assertIsNotNone(ansi_re.search(vt), f"missing ANSI palette in {scheme} board:\n{vt!r}")
            vt_lines = vt.splitlines()
            card_vt = next(ln for ln in vt_lines if "┏" in ln and "claude" in ln)
            act_vt = next(ln for ln in vt_lines if "› #1" in re.sub(r"\x1b\[[0-9;]*m", "", ln))
            self.assertIsNotNone(rev_re.search(card_vt), f"selected card header missing reverse in {scheme}: {card_vt!r}")
            self.assertIsNotNone(rev_re.search(act_vt), f"selected activity row missing reverse in {scheme}: {act_vt!r}")
            self.assertIn("permission", capture()[10])
            vts[scheme] = vt
        self.assertNotEqual(vts["light"], vts["dark"])

        def press(key, selected):
            self.rex("send-key", "-b", pbid, key, raw=True)
            self.wait(lambda: self.agent_call(pbid, "snapshot")["selected_id"] == ids[selected])

        press("right", 1)
        press("down", 3)
        press("left", 2)
        press("up", 0)
        press("j", 1)
        press("k", 0)
        press("down", 2)
        press("down", 4)
        self.assertIn("Message · #5 opencode", "\n".join(capture()))
        # Help overlay inherits terminal palette with zero hardcoded RGB.
        self.rex("send-key", "-b", pbid, "shift+/", raw=True)
        self.wait(lambda: self.agent_call(pbid, "snapshot")["help_open"])
        help_vts = {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            self.agent_call(pbid, "set_theme", {"scheme": scheme})
            self.agent_call(pbid, "refresh")
            hvt = self.agent_call(pbid, "format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(hvt), f"RGB leaked in {scheme} help:\n{hvt!r}")
            self.assertIsNotNone(ansi_re.search(hvt), f"missing ANSI palette in {scheme} help:\n{hvt!r}")
            help_vts[scheme] = hvt
        self.assertNotEqual(help_vts["light"], help_vts["dark"])
        self.rex("send-key", "-b", pbid, "shift+/", raw=True)
        self.wait(lambda: not self.agent_call(pbid, "snapshot")["help_open"])
        # Preserve selection and show complete cards when the whole roster won't fit.
        self.agent_call(pbid, "resize", {"columns": 62, "rows": 11})
        short = "\n".join(capture())
        self.assertIn("opencode", short)
        self.assertNotIn("claude", short)
        self.assertIn(poses["opencode"][1], short)
        self.agent_call(pbid, "resize", {"columns": 17, "rows": 8})
        small = "\n".join(capture())
        self.assertIn("▸", small)
        self.assertIn("open", small)
        self.assertNotRegex(small, "[▖▗▘▝▜▟▀▄█]")
        compact_vts = {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            self.agent_call(pbid, "set_theme", {"scheme": scheme})
            self.agent_call(pbid, "refresh")
            cvt = self.agent_call(pbid, "format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(cvt), f"RGB leaked in {scheme} compact:\n{cvt!r}")
            self.assertIsNotNone(ansi_re.search(cvt), f"missing ANSI palette in {scheme} compact:\n{cvt!r}")
            compact_vts[scheme] = cvt
        self.assertNotEqual(compact_vts["light"], compact_vts["dark"])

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

    def test_agents_tab_move_scope_and_jump_guards(self):
        # 1. Native path: moving a live error-state agent out of the tab must not
        # fabricate an exited error, and jumping before refresh must be rejected.
        orig_win, orig_bid = self.focus()
        err_status = self.osc7501("error", app="pi", msg="API error live")
        pi_cli = self.make_fake_cli("pi", f"import time\nprint('{err_status}', flush=True)\ntime.sleep(60)\n", "mv1")
        pi_bid = self.rex("split", "-s", self.sid, "-b", orig_bid, "-c", self.main)["block_ids"][0]
        self.rex("send", "--submit", "-b", pi_bid, f"exec {pi_cli}", raw=True)
        tab_panel = self.invoke(action="agents", bid=orig_bid)["created"]["block_id"]
        sess_panel = self.invoke(action="agents_session", bid=orig_bid)["created"]["block_id"]
        snap = self.wait_agents(tab_panel, lambda s: any(
            it["block_id"] == pi_bid and it["state"] == "error" and not it["exited"] for it in s["items"]))
        self.assertEqual(len(snap["items"]), 1)

        tab2 = self.rex("window", "new", "tab2", "-s", self.sid, "-c", self.main)
        tab2_wid, tab2_shell = tab2["window_id"], tab2["block_ids"][0]
        self.rex("move", pi_bid, "right", tab2_shell, "-s", self.sid, raw=True)
        self.rex("focus", orig_bid, raw=True)

        # Jump BEFORE calling refresh on tab_panel: must reject out_of_scope and stay on Tab 1.
        jmp = self.agent_call(tab_panel, "jump", {"block_id": pi_bid})
        self.assertFalse(jmp["ok"])
        self.assertEqual(jmp["reason"], "out_of_scope")
        self.assertEqual(self.focus()[0], orig_win)
        # Tab 1 panel must be empty (no false exited=true entry).
        snap_after = self.agent_call(tab_panel, "refresh")
        self.assertEqual(snap_after["items"], [])
        # pi is still alive and reporting error (exited=false) in Session view.
        snap_sess = self.wait_agents(sess_panel, lambda s: any(
            it["block_id"] == pi_bid and it["window_id"] == tab2_wid and it["state"] == "error" and not it["exited"]
            for it in s["items"]))
        self.assertEqual(next(it for it in snap_sess["items"] if it["block_id"] == pi_bid)["exited"], False)

        # Genuine error exit in Tab 1 is still retained with exited=true.
        s_exit = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=error:app=claude-code:msg=UmVhbCBjcmFzaA==\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(1.0)\n"
            "sys.exit(2)\n", "mv_exit")
        exit_bid = self.rex("split", "-s", self.sid, "-b", orig_bid, "-c", self.main)["block_ids"][0]
        self.rex("send", "--submit", "-b", exit_bid, str(s_exit), raw=True)
        self.wait_agents(tab_panel, lambda s: any(it["block_id"] == exit_bid and it["state"] == "error" for it in s["items"]))
        self.wait_agents(tab_panel, lambda s: any(it["block_id"] == exit_bid and it["exited"] for it in s["items"]))

        # Genuine closed error pane in Tab 1 stays retained with exited=true.
        s_closed = self.make_fake_cli("codex",
            f"import time\nprint('{self.osc7501('error', app='codex', msg='Closed error')}', flush=True)\ntime.sleep(60)\n", "mv_closed")
        closed_bid = self.rex("split", "-s", self.sid, "-b", orig_bid, "-c", self.main)["block_ids"][0]
        self.rex("send", "--submit", "-b", closed_bid, f"exec {s_closed}", raw=True)
        self.wait_agents(tab_panel, lambda s: any(it["block_id"] == closed_bid and it["state"] == "error" for it in s["items"]))
        self.rex("block", "close", "-s", self.sid, closed_bid, raw=True)
        self.wait_agents(tab_panel, lambda s: any(it["block_id"] == closed_bid and it["exited"] for it in s["items"]))

        # Moving the Tab panel itself into Tab 2 must clear Tab 1's retained errors and show Tab 2's live pi.
        self.rex("move", tab_panel, "right", tab2_shell, "-s", self.sid, raw=True)
        snap_moved_panel = self.wait_agents(tab_panel, lambda s: (
            s["window_id"] == tab2_wid and [it["block_id"] for it in s["items"]] == [pi_bid]
        ))
        self.assertFalse(snap_moved_panel["items"][0]["exited"])
        self.assertEqual(snap_moved_panel["items"][0]["state"], "error")
        # Temporarily detaching a live error agent must not mark it exited=true.
        self.rex("api", "call", "session.detach_block",
                 json.dumps({"session_id": self.sid, "block_id": pi_bid}), raw=True)
        snap_det = self.agent_call(tab_panel, "refresh")
        self.assertEqual(snap_det["items"], [])
        self.rex("api", "call", "session.move_block", json.dumps({
            "session_id": self.sid, "block_id": pi_bid,
            "anchor_block_id": tab2_shell, "direction": "horizontal", "side": "after",
        }), raw=True)
        snap_re = self.wait_agents(tab_panel, lambda s: (
            [it["block_id"] for it in s["items"]] == [pi_bid]
            and s["items"][0]["state"] == "error" and not s["items"][0]["exited"]
        ))
        self.assertFalse(snap_re["items"][0]["exited"])
        self.rex("block", "close", "-s", self.sid, tab_panel, raw=True)
        self.rex("block", "close", "-s", self.sid, sess_panel, raw=True)
        self.rex("window", "close", "-s", self.sid, tab2_wid, raw=True)

        # 2. Kitty path: moving error-state pi out of Tab 1 must block client.perform on Enter.
        self.install_test_bees()
        terminal = self.home / "rexue_agents_kitty.lua"
        orig_kitty = terminal.read_text()
        terminal.write_text(r"""
local real_call, dir = rex.call, rex.fs.script_dir()
rex.call = function(name, args)
  if name == "client.list" then
    return {clients = {{client_id = "local-app"}}}
  elseif name == "client.perform" then
    assert(rex.fs.write(dir .. "/requested", args.args.session_id .. "|" .. args.args.window_id))
    return {performed_by = args.client_id}
  end
  local result, err = real_call(name, args)
  if name == "session.list_blocks" and result and result.blocks then
    for _, b in ipairs(result.blocks) do
      if b.block_id == os.getenv("REX_BLOCK") then b.owner = "local-app" end
    end
  end
  return result, err
end
""" + orig_kitty)
        k_win, k_pi = self.open_agent_pane("k-tab1", pi_cli)
        k_tab2 = self.rex("window", "new", "k-tab2", "-s", self.sid, "-c", self.main)
        k_tab2_wid, k_tab2_shell = k_tab2["window_id"], k_tab2["block_ids"][0]
        k_board = self.invoke(action="agents", bid=k_pi)["created"]["block_id"]

        def k_screen():
            return self.rex("capture", "-b", k_board, "--trim", raw=True)

        self.wait(lambda: "API error live" in k_screen())
        requested = self.home / "requested"
        requested.unlink(missing_ok=True)
        self.rex("move", k_pi, "right", k_tab2_shell, "-s", self.sid, raw=True)
        self.rex("focus", k_board, raw=True)
        self.rex("send-key", "-b", k_board, "enter", raw=True)
        self.wait(lambda: "Pane moved out of tab" in k_screen())
        self.assertFalse(requested.exists(), "Tab-scoped Kitty Enter must not call client.perform for another tab")
        self.assertEqual(self.focus(), (k_win, k_board))
        self.assertNotIn("exited", k_screen())
        self.rex("send-key", "-b", k_board, "q", raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_window_move_across_sessions(self):
        # Set up two sessions so self.sid stays open with agy when move_wid leaves.
        agy_status = self.osc7501("idle", app="antigravity", msg="Stay in sid1")
        agy_cli = self.make_fake_cli("agy", f"import time\nprint('{agy_status}', flush=True)\ntime.sleep(60)\n", "wm_agy")
        self.rex("send", "--submit", "-b", self.bid, f"exec {agy_cli}", raw=True)

        dest = self.rex("new", "dest-sess", "-c", self.main)
        sid2 = dest["session_id"]
        _, codex_bid = self.focus(sid2)
        codex_status = self.osc7501("done", app="codex", msg="Already in sid2")
        codex_cli = self.make_fake_cli("codex", f"import time\nprint('{codex_status}', flush=True)\ntime.sleep(60)\n", "wm_codex")
        self.rex("send", "--submit", "-b", codex_bid, f"exec {codex_cli}", raw=True)

        pi_status = self.osc7501("working", app="pi", msg="Moving tab work")
        pi_cli = self.make_fake_cli("pi", f"import time\nprint('{pi_status}', flush=True)\ntime.sleep(60)\n", "wm_pi")
        move_wid, pi_bid = self.open_agent_pane("move-tab", pi_cli)

        tab_panel = self.invoke(action="agents", bid=pi_bid)["created"]["block_id"]
        sess_panel = self.invoke(action="agents_session", bid=pi_bid)["created"]["block_id"]
        snap_t_before = self.wait_agents(tab_panel, lambda s: [it["block_id"] for it in s["items"]] == [pi_bid])
        self.assertEqual(snap_t_before["session_id"], self.sid)
        snap_s_before = self.wait_agents(sess_panel, lambda s: {it["block_id"] for it in s["items"]} == {pi_bid, self.bid})
        self.assertEqual(snap_s_before["session_id"], self.sid)

        # Move the entire tab (pi + tab_panel + sess_panel) to sid2.
        self.rex("window", "move", move_wid, "--to", sid2, raw=True)

        # Native Tab panel tracks sid2 and keeps pi working.
        snap_t_after = self.wait_agents(tab_panel, lambda s: (
            s["session_id"] == sid2 and s["window_id"] == move_wid
            and [it["block_id"] for it in s["items"]] == [pi_bid]
        ))
        self.assertEqual(snap_t_after["items"][0]["session_id"], sid2)
        self.assertEqual(snap_t_after["items"][0]["state"], "working")
        self.assertFalse(snap_t_after["items"][0]["exited"])
        jmp = self.agent_call(tab_panel, "jump", {"block_id": pi_bid})
        self.assertTrue(jmp["ok"])
        self.assertEqual(jmp["session_id"], sid2)
        self.assertEqual(self.focus(sid2), (move_wid, pi_bid))

        # Native Session panel tracks sid2 (pi + codex, no agy and no false exited error).
        snap_s_after = self.wait_agents(sess_panel, lambda s: (
            s["session_id"] == sid2 and {it["block_id"] for it in s["items"]} == {pi_bid, codex_bid}
        ))
        self.assertNotIn(self.bid, {it["block_id"] for it in snap_s_after["items"]})
        self.assertTrue(all(not it["exited"] for it in snap_s_after["items"]))
        self.rex("block", "close", "-s", sid2, tab_panel, raw=True)
        self.rex("block", "close", "-s", sid2, sess_panel, raw=True)

        # Kitty Tab panel: moving a window from disposable session A to sid2 and
        # destroying A must migrate the detached controller into sid2 and keep
        # the Kitty Agents pane and pi alive in sid2.
        self.install_test_bees()
        src_a = self.rex("new", "src-sess", "-c", self.main)
        sid_a = src_a["session_id"]
        k_tab = self.rex("window", "new", "k-move-tab", "-s", sid_a, "-c", self.main,
                         "--shell=none", "--", str(pi_cli))
        k_wid, k_pi = k_tab["window_id"], k_tab["block_ids"][0]
        k_board = self.invoke(action="agents", sid=sid_a, bid=k_pi)["created"]["block_id"]

        def k_controllers(target_sid):
            listed = self.rex("do", "-s", target_sid, "-e",
                              'return rex.call("session.list_blocks", { session_id = rex.session_id })')
            return [b["block_id"] for b in listed["blocks"]
                    if b["placement"] == "detached" and b["flavor"] == "rexue.agents.view"]

        def k_screen():
            return self.rex("capture", "-b", k_board, "--trim", raw=True)

        self.wait(lambda: "Moving tab work" in k_screen())
        self.assertEqual(len(k_controllers(sid_a)), 1)
        self.assertEqual(len(k_controllers(sid2)), 0)
        self.rex("window", "move", k_wid, "--to", sid2, raw=True)

        # Controller migrates to sid2 and old controller in sid_a is cleaned up.
        self.wait(lambda: len(k_controllers(sid_a)) == 0 and len(k_controllers(sid2)) == 1)
        ctrl_b, = k_controllers(sid2)
        snap_k = self.wait_agents(ctrl_b, lambda s: (
            s["session_id"] == sid2 and s["window_id"] == k_wid
            and [it["block_id"] for it in s["items"]] == [k_pi]
        ))
        self.assertEqual(snap_k["items"][0]["session_id"], sid2)
        self.assertFalse(snap_k["items"][0]["exited"])

        # Destroying old session A must NOT kill the Kitty Agents pane or pi in sid2.
        self.rex("api", "call", "session.destroy", json.dumps({"session_id": sid_a}), raw=True)
        self.wait(lambda: sid_a not in {s["session_id"] for s in self.rex("ls")["sessions"]})
        self.wait(lambda: "Moving tab work" in k_screen())
        self.rex("focus", k_board, raw=True)
        self.rex("send-key", "-b", k_board, "d", raw=True)
        self.wait(lambda: k_pi in k_screen())
        self.rex("send-key", "-b", k_board, "enter", raw=True)
        self.wait(lambda: self.focus(sid2) == (k_wid, k_pi))
        self.rex("send-key", "-b", k_board, "q", raw=True)
        self.wait(lambda: not k_controllers(sid2))
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_detach_and_reattach(self):
        self.install_test_bees()
        status = self.osc7501("working", app="pi", msg="Survive detach")
        pi_cli = self.make_fake_cli("pi", f"import time\nprint('{status}', flush=True)\ntime.sleep(60)\n", "kd_pi")
        _, k_pi = self.open_agent_pane("kd-tab", pi_cli)
        k_board = self.invoke(action="agents", bid=k_pi)["created"]["block_id"]

        def list_blocks():
            listed = self.rex("do", "-s", self.sid, "-e",
                              'return rex.call("session.list_blocks", { session_id = rex.session_id })')
            return {b["block_id"]: b for b in listed["blocks"]}

        def k_controllers():
            return [bid for bid, b in list_blocks().items()
                    if b["placement"] == "detached" and b["flavor"] == "rexue.agents.view"]

        def k_screen():
            return self.rex("capture", "-b", k_board, "--trim", raw=True)

        self.wait(lambda: "Survive detach" in k_screen())
        ctrl, = k_controllers()

        # Temporarily detaching the Kitty host must NOT close its detached controller.
        self.rex("api", "call", "session.detach_block",
                 json.dumps({"session_id": self.sid, "block_id": k_board}), raw=True)
        self.agent_call(ctrl, "refresh")
        blocks_det = list_blocks()
        self.assertEqual(blocks_det[k_board]["placement"], "detached")
        self.assertEqual(blocks_det[ctrl]["placement"], "detached")

        # Re-attaching restores live rendering and key handling without stale notices.
        self.rex("api", "call", "session.move_block", json.dumps({
            "session_id": self.sid, "block_id": k_board,
            "anchor_block_id": k_pi, "direction": "horizontal", "side": "after",
        }), raw=True)
        snap_re = self.wait_agents(ctrl, lambda s: [it["block_id"] for it in s["items"]] == [k_pi])
        self.assertEqual(snap_re["items"][0]["state"], "working")
        self.assertFalse(snap_re["items"][0]["exited"])
        self.wait(lambda: "Survive detach" in k_screen() and "Tab unavailable" not in k_screen())
        self.rex("focus", k_board, raw=True)
        self.rex("send-key", "-b", k_board, "d", raw=True)
        self.wait(lambda: k_pi in k_screen())
        self.rex("send-key", "-b", k_board, "q", raw=True)
        self.wait(lambda: not k_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_ui_and_interaction_regressions(self):
        # Agents: compact list at w=22, wide-short down step=1, ? help, Esc closes help/detail/Agents(All), unrelated shell storm ignored.
        pi_cli = self.make_fake_cli("pi", "import time\ntime.sleep(60)\n", "ui_reg_pi")
        agy_cli = self.make_fake_cli("agy", "import time\ntime.sleep(60)\n", "ui_reg_agy")
        _, b1 = self.open_agent_pane("ur1", pi_cli)
        self.open_agent_pane("ur2", agy_cli)
        board = self.invoke(action="agents_all", bid=self.bid)["created"]
        abid = board["block_id"]
        def capture():
            return self.rex("capture", "-b", abid, "--trim", raw=True)
        self.wait_agents(abid, lambda s: len(s["items"]) == 2)
        # Compact list at w=22 (no crushed bee sprite).
        self.agent_call(abid, "resize", {"columns": 22, "rows": 14})
        cap22 = capture()
        self.assertNotIn("▖▖", cap22)
        # Wide-short compact list (112x3: board height 2 < CARD_ROWS 3) down moves by 1 row, not columns.
        self.agent_call(abid, "resize", {"columns": 112, "rows": 3})
        self.assertTrue(self.agent_call(abid, "select", {"index": 1})["ok"])
        s0 = self.agent_call(abid, "snapshot")
        self.assertEqual(s0["selected_id"], s0["items"][0]["block_id"])
        self.rex("send-key", "-s", self.sid, "-b", abid, "down", raw=True)
        self.wait(lambda: self.agent_call(abid, "snapshot")["selected_id"] == s0["items"][1]["block_id"])
        # Unrelated non-agent shell title changes do NOT fire events on the Agents board.
        before_ev = self.agent_call(abid, "snapshot")["stats"]["events"]
        self.rex("send", "--submit", "-b", self.bid, "printf '\\033]0;noise-1\\033\\\\\\033]0;noise-2\\033\\\\'", raw=True)
        time.sleep(0.3)
        after_ev = self.agent_call(abid, "snapshot")["stats"]["events"]
        self.assertEqual(after_ev, before_ev)
        # ? toggles help, Esc closes help -> detail -> floating Agents (All).
        self.agent_call(abid, "resize", {"columns": 80, "rows": 20})
        self.rex("send", "-s", self.sid, "-b", abid, "?", raw=True)
        self.wait(lambda: "Agents — Shortcuts" in capture())
        self.rex("send-key", "-s", self.sid, "-b", abid, "escape", raw=True)
        self.wait(lambda: "Agents — Shortcuts" not in capture())
        self.rex("send-key", "-s", self.sid, "-b", abid, "d", raw=True)
        self.wait(lambda: self.agent_call(abid, "snapshot")["detail_open"] is True)
        self.rex("send-key", "-s", self.sid, "-b", abid, "escape", raw=True)
        self.wait(lambda: self.agent_call(abid, "snapshot")["detail_open"] is False)
        # The press closes the floating board before a release can reach it.
        self.rex("block", "send-key", "-s", self.sid, "-b", abid, "--action", "press", "escape", raw=True)
        self.wait(lambda: all(b["block_id"] != abid for b in self.agents_session_blocks()))
        self.assertTrue(b1)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_anim_esc_label_and_cache_gc(self):
        self.install_test_bees()

        # Item 6: working animation advances seq and Kitty screen toggles ●/• working.
        pi_status = self.osc7501("working", app="pi", msg="Building")
        pi_body = f"import time\nprint('{pi_status}', flush=True)\ntime.sleep(60)\n"
        pi_wid, pi_bid = self.open_agent_pane("work-tab", self.make_fake_cli("pi", pi_body, "k_reg_pi"))

        def wait_screen(bid, predicate, timeout=8):
            screen = ""
            def check():
                nonlocal screen
                screen = self.rex("capture", "-s", self.sid, "-b", bid, "--trim", raw=True)
                return predicate(screen)
            try:
                self.wait(check, timeout=timeout)
            except AssertionError as err:
                self.fail(f"{err}\nLast screen:\n{screen}")
            return screen

        def block_map():
            return {b["block_id"]: b for w in self.snapshot()["windows"]
                    for layer in w["layers"] for b in layer["blocks"]}

        sess_panel = self.invoke(action="agents_session", bid=self.bid)["created"]
        spbid = sess_panel["block_id"]
        wait_screen(spbid, lambda s: "work-tab" in s and "Building" in s)
        s_ctrl, = self.agents_controllers()
        seen_marks = set()
        seen_seqs = set()
        def collect_anim():
            scr = self.rex("capture", "-s", self.sid, "-b", spbid, "--trim", raw=True)
            for mark in ("● working", "• working"):
                if mark in scr:
                    seen_marks.add(mark)
            seen_seqs.add(self.agent_call(s_ctrl, "image_frame")["seq"])
            return len(seen_marks) == 2 and len(seen_seqs) >= 2
        self.wait(collect_anim, timeout=8)

        # Item 8: renaming another tab updates seq and Kitty host screen without calling refresh RPC.
        # Stop the working agent so animation ticks do not mask whether rename bumped seq.
        self.rex("api", "call", "session.close_window", json.dumps({"session_id": self.sid, "window_id": pi_wid}), raw=True)
        agy_status = self.osc7501("idle", app="antigravity", msg="Waiting")
        agy_body = f"import time\nprint('{agy_status}', flush=True)\ntime.sleep(60)\n"
        agy_wid, agy_bid = self.open_agent_pane("first-label", self.make_fake_cli("agy", agy_body, "k_reg_agy"))
        wait_screen(spbid, lambda s: "first-label" in s and "Waiting" in s)
        self.wait(lambda: not self.agent_call(s_ctrl, "snapshot")["animating"])
        seq_before = self.agent_call(s_ctrl, "image_frame")["seq"]
        self.rex("window", "rename", agy_wid, "second-label", raw=True)
        self.wait(lambda: any(it["block_id"] == agy_bid and it["window_label"] == "second-label"
                              for it in self.agent_call(s_ctrl, "snapshot")["items"]))
        self.wait(lambda: self.agent_call(s_ctrl, "image_frame")["seq"] > seq_before)
        wait_screen(spbid, lambda s: "second-label" in s)

        # Item 7: Kitty Agents (All) Esc closes help -> detail -> host + detached controller (no respawn).
        all_panel = self.invoke(action="agents_all", bid=self.bid)["created"]
        abid = all_panel["block_id"]
        wait_screen(abid, lambda s: "second-label" in s and "Waiting" in s)
        all_ctrls_before = set(self.agents_controllers())
        self.assertEqual(len(all_ctrls_before), 2)
        all_ctrl, = all_ctrls_before - {s_ctrl}

        self.rex("send", "-s", self.sid, "-b", abid, "?", raw=True)
        wait_screen(abid, lambda s: "Agents — Shortcuts" in s)
        self.rex("send-key", "-s", self.sid, "-b", abid, "escape", raw=True)
        wait_screen(abid, lambda s: "Agents — Shortcuts" not in s and "Waiting" in s)
        self.assertIn(abid, block_map())
        self.assertIn(all_ctrl, self.agents_controllers())

        self.rex("send-key", "-s", self.sid, "-b", abid, "d", raw=True)
        self.wait(lambda: self.agent_call(all_ctrl, "snapshot")["detail_open"] is True)
        self.rex("send-key", "-s", self.sid, "-b", abid, "escape", raw=True)
        self.wait(lambda: self.agent_call(all_ctrl, "snapshot")["detail_open"] is False)
        self.assertIn(abid, block_map())
        self.assertIn(all_ctrl, self.agents_controllers())

        self.rex("send-key", "-s", self.sid, "-b", abid, "escape", raw=True)
        self.wait(lambda: abid not in block_map() and all_ctrl not in self.agents_controllers())
        time.sleep(0.3)
        self.assertEqual(set(self.agents_controllers()), {s_ctrl})

        # Item 9: closing 6 terminal panes prunes shared_proc_cache instead of leaking closed IDs.
        extra_wids = []
        for i in range(6):
            tab = self.rex("window", "new", f"gc-{i}", "-s", self.sid, "-c", self.main,
                           "--shell=none", "--", "/bin/sleep", "60")
            extra_wids.append(tab["window_id"])
        snap_high = self.agent_call(s_ctrl, "refresh")
        self.assertGreaterEqual(snap_high["stats"]["cache_sizes"]["proc"], 7)
        for wid in extra_wids:
            self.rex("api", "call", "session.close_window", json.dumps({"session_id": self.sid, "window_id": wid}), raw=True)
        time.sleep(0.25)
        snap_low = self.agent_call(s_ctrl, "refresh")
        self.assertLessEqual(snap_low["stats"]["cache_sizes"]["proc"], 2)

        self.rex("send-key", "-s", self.sid, "-b", spbid, "q", raw=True)
        self.wait(lambda: spbid not in block_map() and not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_rename_fixed_age(self):
        # Pin format_age in the private test copy before server start so age ticks cannot mask missing fingerprint fields.
        self.install_test_bees()
        agents_copy = self.home / "rexue_agents.lua"
        orig = agents_copy.read_text()
        target_sig = "local function format_age(now_sec, ts_sec)\n  if not ts_sec then return \"\" end"
        self.assertIn(target_sig, orig)
        agents_copy.write_text(orig.replace(target_sig, "local function format_age(now_sec, ts_sec)\n  if true then return \"1h\" end", 1))
        self.stop()
        sock = self.home / "test.sock"
        if sock.exists():
            sock.unlink()
        self.server = subprocess.Popen([
            "rex", "server", "run", "--listen", self.endpoint, "--restore=false",
            "--config", self.home / self.config, "--state-dir", self.home / "state", *self.server_args,
        ], env=self.env, stdout=self.log, stderr=self.log)
        self.wait(lambda: sock.exists())
        self.assertEqual(self.rex("whoami")["pid"], self.server.pid)
        self.sid = self.rex("new", "fixture", "-c", self.main)["session_id"]
        self.bid = self.focus()[1]
        self.ready(self.bid, self.main)
        self.wait_for_plugin("rexue.agents.view")

        agy_status = self.osc7501("idle", app="antigravity", msg="Waiting")
        agy_body = f"import time\nprint('{agy_status}', flush=True)\ntime.sleep(60)\n"
        agy_wid, agy_bid = self.open_agent_pane("first-label", self.make_fake_cli("agy", agy_body, "k_fix_age"))

        def wait_screen(bid, predicate, timeout=8):
            screen = ""
            def check():
                nonlocal screen
                screen = self.rex("capture", "-s", self.sid, "-b", bid, "--trim", raw=True)
                return predicate(screen)
            try:
                self.wait(check, timeout=timeout)
            except AssertionError as err:
                self.fail(f"{err}\nLast screen:\n{screen}")
            return screen

        def block_map():
            return {b["block_id"]: b for w in self.snapshot()["windows"]
                    for layer in w["layers"] for b in layer["blocks"]}

        sess_panel = self.invoke(action="agents_session", bid=self.bid)["created"]
        spbid = sess_panel["block_id"]
        wait_screen(spbid, lambda s: "first-label" in s and "Waiting" in s)
        ctrl, = self.agents_controllers()
        snap0 = self.agent_call(ctrl, "snapshot")
        self.assertFalse(snap0["animating"])
        item0 = next(it for it in snap0["items"] if it["block_id"] == agy_bid)
        self.assertEqual(item0["age"], "1h")
        seq_before = self.agent_call(ctrl, "image_frame")["seq"]

        self.rex("window", "rename", agy_wid, "second-label", raw=True)
        self.wait(lambda: any(it["block_id"] == agy_bid and it["window_label"] == "second-label" and it["age"] == "1h"
                              for it in self.agent_call(ctrl, "snapshot")["items"]))
        self.wait(lambda: self.agent_call(ctrl, "image_frame")["seq"] > seq_before)
        wait_screen(spbid, lambda s: "second-label" in s)
        self.rex("send-key", "-s", self.sid, "-b", spbid, "q", raw=True)
        self.wait(lambda: spbid not in block_map() and not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_idle_skips_vt_format(self):
        # Instrument the private copy of rexue_agents_kitty.lua to count image_frame vs format(vt) calls while idle.
        self.install_test_bees()
        counts_file = self.home / "kitty_rpc_counts.txt"
        kitty_copy = self.home / "rexue_agents_kitty.lua"
        src = kitty_copy.read_text()
        log_fn = f'local function _cnt(ch) local f = io.open({json.dumps(str(counts_file))}, "a") if f then f:write(ch) f:close() end end\n'
        i_target = 'local frame = controller_method("image_frame")'
        f_target = 'local fmt = controller_method("format", { format = "vt" })'
        self.assertIn(i_target, src)
        self.assertIn(f_target, src)
        src = log_fn + src.replace(i_target, '_cnt("i") ' + i_target, 1).replace(f_target, '_cnt("f") ' + f_target, 1)
        kitty_copy.write_text(src)

        panel = self.invoke(action="agents_session", bid=self.bid)["created"]
        spbid = panel["block_id"]
        self.wait(lambda: "No running agents in this session" in self.rex("capture", "-s", self.sid, "-b", spbid, "--trim", raw=True))
        time.sleep(1.5)
        counts_file.write_text("")
        time.sleep(3.2)
        sample = counts_file.read_text()
        i_count = sample.count("i")
        f_count = sample.count("f")
        print(f"\n[perf] kitty_idle_3.2s image_frame={i_count} format_vt={f_count}")
        self.assertGreaterEqual(i_count, 6, sample)
        self.assertEqual(f_count, 0, sample)

        # Live OSC 997 Dark/Light theme switches while idle must trigger a VT redraw.
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": spbid, "method": "write", "args": {"data": "\x1b[?997;2n"},
        }), raw=True)
        self.wait(lambda: counts_file.read_text().count("f") >= 1)
        after_light = counts_file.read_text().count("f")
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": spbid, "method": "write", "args": {"data": "\x1b[?997;1n"},
        }), raw=True)
        self.wait(lambda: counts_file.read_text().count("f") > after_light)

        self.rex("send-key", "-s", self.sid, "-b", spbid, "q", raw=True)
        self.wait(lambda: not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_graphics_render_replies_ok(self):
        self.install_test_bees()
        replies_file = self.home / "kitty_replies.log"
        kitty_copy = self.home / "rexue_agents_kitty.lua"
        src = kitty_copy.read_text()
        self.assertIn(",q=2", src)
        drain_target = '''      elseif seq == "_" or seq == "]" or seq == "P" then
        -- Drain APC/OSC/DCS reply body until BEL or ST (ESC \\) so bytes don't leak as keys.
        local prev = ""
        for _ = 1, 256 do
          local byte = tty:read(1)
          if not byte or byte == "\\7" or (prev == ESC and byte == "\\\\") then break end
          prev = byte
        end
        key = nil'''
        drain_replacement = f'''      elseif seq == "_" or seq == "]" or seq == "P" then
        -- Drain APC/OSC/DCS reply body until BEL or ST (ESC \\) so bytes don't leak as keys.
        local prev, buf = "", {{}}
        for _ = 1, 256 do
          local byte = tty:read(1)
          if not byte or byte == "\\7" or (prev == ESC and byte == "\\\\") then break end
          buf[#buf + 1] = byte
          prev = byte
        end
        if seq == "_" then
          local body = table.concat(buf):gsub("\\27$", "")
          if body:sub(1, 1) == "G" then
            local f = io.open({json.dumps(str(replies_file))}, "a")
            if f then f:write(body .. "\\n") f:close() end
          end
        end
        key = nil'''
        self.assertIn(drain_target, src)
        src = src.replace(",q=2", "").replace(drain_target, drain_replacement, 1)
        kitty_copy.write_text(src)

        def make_pi(state, message, subdir):
            status = self.osc7501(state, app="pi", msg=message)
            body = f"import time\nprint('{status}', flush=True)\ntime.sleep(60)\n"
            return self.make_fake_cli("pi", body, subdir=subdir)

        _, pi1_bid = self.open_agent_pane("pi-tab", make_pi("working", "Working one", "bin1"))
        pi2_bid = self.rex("split", "-s", self.sid, "-b", pi1_bid, "--shell=none", "--",
                           str(make_pi("idle", "Idle two", "bin2")))["block_ids"][0]
        self.assertNotEqual(pi1_bid, pi2_bid)

        panel = self.invoke(action="agents", bid=pi1_bid)["created"]
        pbid = panel["block_id"]
        self.wait(lambda: all(
            msg in self.rex("capture", "-s", self.sid, "-b", pbid, "--trim", raw=True)
            for msg in ("Working one", "Idle two")
        ))
        controller, = self.agents_controllers()
        initial_poses = {
            (img["x"], img["y"]): img["pose"]
            for img in self.agent_call(controller, "image_frame")["images"]
            if img["agent"] == "pi"
        }
        self.assertEqual(len(initial_poses), 2)
        self.wait(lambda: any(
            img["agent"] == "pi" and initial_poses.get((img["x"], img["y"])) not in (None, img["pose"])
            for img in self.agent_call(controller, "image_frame")["images"]
        ))

        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": pbid, "method": "resize",
            "args": {"columns": 90, "rows": 36},
        }), raw=True)
        self.wait(lambda: any(
            img["agent"] == "queen"
            for img in self.agent_call(controller, "image_frame")["images"]
        ))

        def read_replies():
            if not replies_file.exists():
                return []
            return [line.strip() for line in replies_file.read_text().splitlines() if line.strip()]

        self.wait(lambda: len(read_replies()) >= 4)
        replies = read_replies()
        self.assertGreaterEqual(len(replies), 4, replies)
        for line in replies:
            self.assertRegex(line, r"^Gi=\d+;OK$", f"Unexpected Kitty reply: {line!r} in {replies!r}")

        self.rex("send-key", "-s", self.sid, "-b", pbid, "q", raw=True)
        self.wait(lambda: not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_message_steps_scrollback_and_l1_authority(self):
        # 1. Real-like agy with L1 msg=None + alt-screen steps + OSC/APC injection + narrow Rexue Studio width.
        agy_cli = self.make_fake_cli("agy",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=antigravity:title=LiveTask\\x1b\\\\')\n"
            "sys.stdout.write('▸ Reading /Users/example/projects/very/deep/path/rexue_agents.lua\\r\\n')\n"
            "sys.stdout.write('▸ Running command: python3 tests/agents_steps.py\\r\\n')\n"
            "sys.stdout.write('\\x1b[31mError: assertion failed\\x1b[0m\\x1b]2;EVIL_OSC\\x07\\x1b_Ga=T;AAAA\\x1b\\\\\\r\\n')\n"
            "sys.stdout.write('⠋ Thinking... 1.2s\\r\\n')\n"
            "sys.stdout.write('────────────────────────────────────────────────────────────\\r\\n')\n"
            "sys.stdout.write('Type a message... alt+m model · esc cancel\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "live1")
        # 2. Primary-screen 400-line scrollback tail check (verifies active viewport fix for L3 fallback).
        l3_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "for i in range(1, 401):\n"
            "    sys.stdout.write(f'line-{i:04d} filler=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n')\n"
            "sys.stdout.write('Do you want to allow this command?\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "live_l3")
        # 3. L1 idle with stale permission prompt text MUST stay idle (state machine isolation).
        l1_cli = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=idle:app=pi\\x1b\\\\')\n"
            "sys.stdout.write('History: Do you want to allow this command?\\n')\n"
            "sys.stdout.write('All 14 tests OK\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "live_l1_auth")

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 26})
        _, agy_bid = self.open_agent_pane("agy-live", agy_cli)
        _, l3_bid = self.open_agent_pane("codex-tail", l3_cli)
        _, pi_bid = self.open_agent_pane("pi-auth", l1_cli)

        snap = self.wait_agents(panel, lambda s: len(s["items"]) == 3 and all(
            it["source"] == "L1" for it in s["items"] if it["block_id"] == pi_bid
        ) and any(it["block_id"] == l3_bid and it["state"] == "blocked" for it in s["items"]))
        by_id = {it["block_id"]: it for it in snap["items"]}
        self.assertEqual(by_id[l3_bid]["state"], "blocked")
        self.assertEqual(by_id[l3_bid]["source"], "L3")
        self.assertEqual(by_id[pi_bid]["state"], "idle")
        self.assertEqual(by_id[pi_bid]["source"], "L1")

        self.agent_call(panel, "select", {"block_id": agy_bid})
        self.wait(lambda: any("Error: assertion failed" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == agy_bid)))
        cap_wide = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("Message", cap_wide)
        self.assertIn("⚙ 2 tools", cap_wide)
        self.assertIn("Error: assertion failed", cap_wide)
        self.assertNotIn("EVIL_OSC", cap_wide)
        self.assertNotIn("_Ga=T", cap_wide)
        self.assertNotIn("esc cancel", cap_wide)

        # Expanded mode (`e`) unfolds individual tools and shortens long paths cleanly at narrow 34x24.
        self.agent_call(panel, "toggle_expand")
        cap_wide_exp = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("Read /Users/example/", cap_wide_exp)
        self.assertIn("Error: assertion failed", cap_wide_exp)
        self.agent_call(panel, "resize", {"columns": 34, "rows": 24})
        cap_narrow = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("Message", cap_narrow)
        self.assertIn("…", cap_narrow)
        self.assertIn("Error: assertion failed", cap_narrow)
        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_tail_blob_read_and_l1_l3_message_guards(self):
        # Active viewport > 15 KiB with CJK table rows (exceeds 8192-byte single format page).
        # Wait until both panes confirm resize(211, 60) before writing so unwrap/active stay > 8 KiB.
        big_go = self.home / "big_go"
        agy_done = self.home / "agy_done"
        l3_done = self.home / "l3_done"
        agy_big = self.make_fake_cli("agy",
            "import os, sys, time\n"
            f"go, done = {str(big_go)!r}, {str(agy_done)!r}\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=antigravity:title=BigScreen\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(go): time.sleep(0.02)\n"
            "sys.stdout.write('\\x1b[2J\\x1b[H')\n"
            "row = '│ ' + ('中文表格列测试内容' * 10) + ' │\\r\\n'\n"
            "for i in range(57):\n"
            "    sys.stdout.write(f'{i:02d}' + row)\n"
            "sys.stdout.write('▸ Editing final_tail_step.lua\\r\\n')\n"
            "sys.stdout.flush()\n"
            "open(done, 'w').write('ok')\n"
            "time.sleep(60)\n", "big_agy")
        l3_big = self.make_fake_cli("codex",
            "import os, sys, time\n"
            f"go, done = {str(big_go)!r}, {str(l3_done)!r}\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(go): time.sleep(0.02)\n"
            "sys.stdout.write('\\x1b[2J\\x1b[H')\n"
            "row = '│ ' + ('宽屏中文权限测试数据' * 9) + ' │\\r\\n'\n"
            "for i in range(57):\n"
            "    sys.stdout.write(f'{i:02d}' + row)\n"
            "sys.stdout.write('Do you want to allow this command?\\r\\n')\n"
            "sys.stdout.flush()\n"
            "open(done, 'w').write('ok')\n"
            "time.sleep(60)\n", "big_l3")
        # L1 working with old msg + 5 steps + ticking timer must NOT re-push old L1 or duplicate steps.
        l1_old = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=pi:msg=SW5pdGlhbCB0YXNr\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(0.2)\n"
            "for t in (1, 2, 3, 4, 5, 6):\n"
            "    sys.stdout.write('\\x1b[H\\x1b[2J')\n"
            "    for ch in ('a', 'b', 'c', 'd', 'e'):\n"
            "        sys.stdout.write(f'→ read {ch}.lua\\r\\n')\n"
            "    sys.stdout.write(f'⠋ Working... ({t}s)\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    time.sleep(0.35)\n"
            "time.sleep(60)\n", "l1_old_5")
        # L3-only pane with pure spinner must NOT append spinner as latest step in Message.
        l3_spin = self.make_fake_cli("grok",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('$ echo hi\\r\\n')\n"
            "sys.stdout.write('⠋ Thinking... (2s)\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "l3_spin")

        # Item A: L3-only prompt echoes must NOT trigger working/error/blocked or appear in Message.
        l3_echo_1 = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Reading plan.py\\n')\n"
            "sys.stdout.write('❯ 请检查我的输入回显\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "echo1")
        l3_echo_2 = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Reading plan.py\\n')\n"
            "sys.stdout.write('› 解释一下 authentication failed 的含义\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "echo2")
        l3_echo_3 = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Reading plan.py\\n')\n"
            "sys.stdout.write('> 检查此字符串 [y/n] 的解析\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "echo3")
        l3_real_allow = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Reading plan.py\\n')\n"
            "sys.stdout.write('Do you want to allow this? [y/n]\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "echo_ok")
        # Item B: blocked permission L1 msg + 6 Reading file steps on a 34x18 panel MUST keep permission visible.
        blk_narrow = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J')\n"
            "sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QWxsb3cgd3JpdGUgdG8gUkVBRE1FPw==\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(0.15)\n"
            "for i in range(6):\n"
            "    sys.stdout.write(f'⏺ Reading file{i}.py\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "blk_n34")

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 28})
        _, agy_bid = self.open_agent_pane("big-agy", agy_big)
        _, l3_bid = self.open_agent_pane("big-l3", l3_big)
        for bid in (agy_bid, l3_bid):
            self.rex("api", "call", "block.method", json.dumps({
                "session_id": self.sid, "block_id": bid, "method": "resize", "args": {"columns": 211, "rows": 60},
            }), raw=True)

        def sized(bid):
            sz = json.loads(self.rex("api", "call", "block.method", json.dumps({
                "session_id": self.sid, "block_id": bid, "method": "size",
            }), raw=True))
            return sz.get("columns") == 211 and sz.get("rows") == 60

        self.wait(lambda: sized(agy_bid) and sized(l3_bid))
        big_go.write_text("go")
        self.wait(lambda: agy_done.exists() and l3_done.exists())
        fmt_args = {
            "format": "text",
            "area": {"from": {"tag": "active", "x": 0, "y": 0}},
            "trim": True,
            "unwrap": True,
            "max_bytes": 8192,
        }
        for bid, tail_marker in (
            (agy_bid, "final_tail_step.lua"),
            (l3_bid, "Do you want to allow this command?"),
        ):
            page1 = json.loads(self.rex("api", "call", "block.method", json.dumps({
                "session_id": self.sid, "block_id": bid, "method": "format", "args": fmt_args,
            }), raw=True))
            self.assertIn("id", page1, f"{bid} did not paginate at 8192 bytes: total={page1.get('total')}")
            self.assertGreater(page1.get("total", 0), 8192, page1)
            self.assertNotIn(tail_marker, page1.get("content", ""), f"{tail_marker} fit on first 8192-byte page")
        _, pi_bid = self.open_agent_pane("l1-old", l1_old)
        _, grok_bid = self.open_agent_pane("l3-spin", l3_spin)
        _, e1_bid = self.open_agent_pane("echo-1", l3_echo_1)
        _, e2_bid = self.open_agent_pane("echo-2", l3_echo_2)
        _, e3_bid = self.open_agent_pane("echo-3", l3_echo_3)
        _, eok_bid = self.open_agent_pane("echo-ok", l3_real_allow)
        _, bn_bid = self.open_agent_pane("blk-n34", blk_narrow)

        snap = self.wait_agents(panel, lambda s: len(s["items"]) == 9 and any(
            it["block_id"] == eok_bid and it["state"] == "blocked" for it in s["items"]
        ) and any(
            it["block_id"] == bn_bid and it["state"] == "blocked" and it["msg"] == "Allow write to README?"
            for it in s["items"]
        ))
        self.wait_agents(panel, lambda s: any(
            it["block_id"] == l3_bid and it["state"] == "blocked" and it["source"] == "L3"
            for it in s["items"]
        ))
        # Verify Item A on L3 states, steps, and actual Message rendering.
        for ebid, draft in (
            (e1_bid, "请检查我的输入回显"),
            (e2_bid, "authentication failed"),
            (e3_bid, "检查此字符串"),
        ):
            self.agent_call(panel, "select", {"block_id": ebid})
            self.wait(lambda b=ebid: any("Reading plan.py" in st for st in
                                         next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == b)))
            e_item = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == ebid)
            self.assertEqual(e_item["state"], "unknown", e_item)
            self.assertEqual(e_item["steps"], ["Reading plan.py"], e_item["steps"])
            e_msg = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
            self.assertIn("⚙ 1 tool", e_msg)
            self.assertNotIn(draft, e_msg)
            self.agent_call(panel, "toggle_expand")
            e_msg_exp = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
            self.assertIn("Read plan.py", e_msg_exp)
            self.assertNotIn(draft, e_msg_exp)
            self.agent_call(panel, "toggle_expand")
        self.agent_call(panel, "select", {"block_id": eok_bid})
        eok_msg = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("Do you want to allow this? [y/n]", eok_msg)

        # Verify Item B on 34x18 narrow/short panel: blocked permission text + Enter handoff stay visible.
        self.agent_call(panel, "select", {"block_id": bn_bid})
        self.wait(lambda: any("file5.py" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bn_bid)))
        self.agent_call(panel, "resize", {"columns": 34, "rows": 18})
        cap_bn = self.rex("capture", "-b", panel, "--trim", raw=True)
        bn_msg = cap_bn.split("Message", 1)[1]
        self.assertIn("Allow write to README?", bn_msg, cap_bn)
        self.assertIn("Enter", bn_msg, cap_bn)
        self.agent_call(panel, "resize", {"columns": 80, "rows": 28})
        self.agent_call(panel, "select", {"block_id": agy_bid})
        self.wait(lambda: any("final_tail_step.lua" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == agy_bid)))
        agy_steps = next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == agy_bid)
        self.assertTrue(all("\ufffd" not in st for st in agy_steps), agy_steps)
        cap_agy = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("⚙ 1 tool", cap_agy)
        self.agent_call(panel, "toggle_expand")
        cap_agy_exp = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("final_tail_step.lua", cap_agy_exp)
        self.agent_call(panel, "toggle_expand")

        self.agent_call(panel, "select", {"block_id": pi_bid})
        self.wait(lambda: (
            lambda it: any("e.lua" in st for st in it["steps"]) and it["digest"]["current"]["action"] != "Initial task"
        )(next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == pi_bid)))
        # Flush the settled frame before opening the 2.2s steady-spinner live_redraws==0 window.
        self.agent_call(panel, "refresh")
        s0 = self.agent_call(panel, "snapshot")["stats"]
        time.sleep(2.2)
        snap_pi = self.agent_call(panel, "snapshot")
        pi_item = next(it for it in snap_pi["items"] if it["block_id"] == pi_bid)
        # global_fold consolidates the 5 reads into a single rolling read milestone.
        self.assertLessEqual(len(pi_item["steps"]), 2, pi_item["steps"])
        self.assertIn("e.lua", pi_item["steps"][-1], pi_item["steps"])
        self.assertEqual(snap_pi["stats"]["live_redraws"] - s0["live_redraws"], 0)
        cap_pi = self.rex("capture", "-b", panel, "--trim", raw=True)
        msg_lines = cap_pi.split("Message", 1)[1].splitlines()
        self.assertFalse(any("Initial task" in ln for ln in msg_lines[-3:]), msg_lines)

        self.agent_call(panel, "select", {"block_id": grok_bid})
        self.wait(lambda: any("echo hi" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == grok_bid)))
        cap_grok = self.rex("capture", "-b", panel, "--trim", raw=True)
        grok_msg = cap_grok.split("Message", 1)[1]
        self.assertNotIn("Thinking...", grok_msg)

        # pi-subagents generic msg merges with title ("reviewer: Running"),
        # streaming text merges in place (gated so panel observes short frame first),
        # ▎ prompt echo is ignored, and │ ● → ✗ / ✓ transitions update rendered Message marks.
        sub_msg_b64 = base64.b64encode(b"Running").decode()
        sub_title_b64 = base64.b64encode(b"reviewer").decode()
        pi_sub_go = self.home / "pi_sub_go"
        pi_sub_cli = self.make_fake_cli("pi",
            "import os, sys, time\n"
            f"go = {str(pi_sub_go)!r}\n"
            f"sys.stdout.write('\\x1b]7501;state=working:app=pi-subagents:title={sub_title_b64}:msg={sub_msg_b64}\\x1b\\\\')\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('  ▎ 提交改动 7:16 PM\\r\\n')\n"
            "sys.stdout.write('  │ ● Skill commit\\r\\n')\n"
            "sys.stdout.write('  │ ● Ran 2 commands\\r\\n')\n"
            "sys.stdout.write('工作区已干净，本地领先 origin/main 两\\r\\n')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(go): time.sleep(0.02)\n"
            "sys.stdout.write('\\x1b[H\\x1b[2J')\n"
            "sys.stdout.write('  ▎ 提交改动 7:16 PM\\r\\n')\n"
            "sys.stdout.write('  │ ✗ Skill commit\\r\\n')\n"
            "sys.stdout.write('  │ ✓ Ran 2 commands\\r\\n')\n"
            "sys.stdout.write('工作区已干净，本地领先 origin/main 两个提交，尚未推送。\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "pi_sub_merge")
        _, pi_sub_bid = self.open_agent_pane("pi-sub", pi_sub_cli)
        self.wait_agents(panel, lambda s: any(
            it["block_id"] == pi_sub_bid and it["msg"] == "reviewer: Running" for it in s["items"]
        ))
        self.agent_call(panel, "select", {"block_id": pi_sub_bid})
        self.wait(lambda: (
            lambda st: ("Skill commit" in st) and any(x.endswith("origin/main 两") for x in st)
        )(next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == pi_sub_bid)))
        pi_sub_go.write_text("go")
        self.wait(lambda: any("两个提交，尚未推送" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == pi_sub_bid)))
        sub_item = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == pi_sub_bid)
        self.assertIn("Skill commit", sub_item["steps"])
        self.assertIn("Ran 2 commands", sub_item["steps"])
        self.assertFalse(any("提交改动" in st for st in sub_item["steps"]), sub_item["steps"])
        self.assertEqual(sum(1 for st in sub_item["steps"] if "工作区已干净" in st), 1, sub_item["steps"])
        cap_sub_collapsed = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("⚙ 2 tools", cap_sub_collapsed)
        self.assertIn("1✓", cap_sub_collapsed)
        self.assertIn("1✕", cap_sub_collapsed)
        self.assertIn("Skill commit", cap_sub_collapsed)
        self.assertIn("两个提交，尚未推送", cap_sub_collapsed)
        self.agent_call(panel, "toggle_expand")
        self.wait(lambda: (
            lambda msg: any("✕" in ln and "Skill commit" in ln for ln in msg)
            and any("✓" in ln and "Bash 2 commands" in ln for ln in msg)
        )(self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1].splitlines()))
        self.agent_call(panel, "toggle_expand")

        # Item 5: generic L1 status deduplicates only against an exact full-title match (never substring).
        l1_cases = (
            ("error", "AI", "Failed", "AI: Failed", "step"),
            ("working", "IT", "Waiting", "IT: Waiting", "action"),
            ("working", "Running", "Running", "Running", "none"),
            ("working", "AI", "Building auth", "Building auth", "action"),
        )
        for idx, (st_name, title, msg_raw, expected, check_mode) in enumerate(l1_cases):
            tb = base64.b64encode(title.encode()).decode()
            mb = base64.b64encode(msg_raw.encode()).decode()
            cli = self.make_fake_cli("pi",
                "import sys, time\n"
                f"sys.stdout.write('\\x1b]7501;state={st_name}:app=pi-subagents:title={tb}:msg={mb}\\x1b\\\\')\n"
                "sys.stdout.flush()\n"
                "time.sleep(60)\n", f"l1_fmt_{idx}")
            _, bid = self.open_agent_pane(f"l1-fmt-{idx}", cli)
            self.wait_agents(panel, lambda s, b=bid, exp=expected, mode=check_mode: any(
                it["block_id"] == b and it["msg"] == exp
                and (mode != "step" or exp in it["steps"])
                and (mode != "action" or it["digest"]["current"]["action"] == exp)
                for it in s["items"]
            ))

        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_message_redesign_tiers_themes_stall_and_handoffs(self):
        # 1. Blocked (permission) + 2. Working with OSC 9;4 progress + 3. Done (unread -> dismissed)
        # 4. Idle (default & L1 msg) + 5. Unknown (L3-only) + 6. Closed exited error + 7. Silent stall -> live recovery.
        stall_go = self.home / "stall_resume"
        wrk_bump = self.home / "wrk_bump"
        subproc_go = self.home / "subproc_exit"
        blk_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app=claude-code:msg=QWxsb3cgQmFzaDogZ2l0IHB1c2g/\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Edited rexue_agents.lua\\r\\n')\n"
            "sys.stdout.write('⏺ Bash(pytest tests/acceptance.py)\\r\\n')\n"
            "sys.stdout.write('  ⎿  18 passed, 0 failed\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_blk")
        wrk_cli = self.make_fake_cli("agy",
            "import os, signal, subprocess, sys, time\n"
            f"bump = {str(wrk_bump)!r}\n"
            f"sub_go = {str(subproc_go)!r}\n"
            "signal.signal(signal.SIGTTOU, signal.SIG_IGN)\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=antigravity:progress=45\\x1b\\\\')\n"
            "sys.stdout.write('▸ Running tests/acceptance.py\\r\\n')\n"
            "sys.stdout.write('已修复窄屏截断问题并补充了 CJK 宽度测试\\r\\n')\n"
            "sys.stdout.flush()\n"
            "child = subprocess.Popen(['sleep', '60'], preexec_fn=os.setpgrp)\n"
            "try:\n"
            "    os.tcsetpgrp(0, child.pid)\n"
            "except OSError:\n"
            "    pass\n"
            "while not os.path.exists(bump): time.sleep(0.02)\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=antigravity:progress=75:msg=U2Vjb25kIHBoYXNl\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(sub_go): time.sleep(0.02)\n"
            "child.terminate()\n"
            "child.wait()\n"
            "try:\n"
            "    os.tcsetpgrp(0, os.getpgrp())\n"
            "except OSError:\n"
            "    pass\n"
            "time.sleep(60)\n", "m_wrk")
        done_cli = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=done:app=pi:msg=QWxsIDE0IHRlc3RzIE9L\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_done")
        idle_empty_cli = self.make_fake_cli("opencode",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=idle:app=opencode\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_idle0")
        idle_msg_cli = self.make_fake_cli("grok",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=idle:app=grok:msg=QXdhaXRpbmcgaW5wdXQ=\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_idle1")
        unk_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Edited notes.md\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_unk")
        err_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=error:app=codex:msg=RmF0YWwgYnVpbGQgZmFpbHVyZQ==\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_err")
        stall_cli = self.make_fake_cli("claude",
            "import os, sys, time\n"
            f"go = {str(stall_go)!r}\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Running cargo test --workspace\\r\\n')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(go): time.sleep(0.05)\n"
            "sys.stdout.write('⏺ Edited src/theme.rs\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "m_stall")

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 24})
        _, blk_bid = self.open_agent_pane("m-blk", blk_cli)
        _, wrk_bid = self.open_agent_pane("m-wrk", wrk_cli)
        _, done_bid = self.open_agent_pane("m-done", done_cli)
        _, idle0_bid = self.open_agent_pane("m-idle0", idle_empty_cli)
        _, idle1_bid = self.open_agent_pane("m-idle1", idle_msg_cli)
        _, unk_bid = self.open_agent_pane("m-unk", unk_cli)
        err_wid, err_bid = self.open_agent_pane("m-err", err_cli)
        _, stall_bid = self.open_agent_pane("m-stall", stall_cli)

        self.wait_agents(panel, lambda s: len(s["items"]) == 8 and all(
            any(it["block_id"] == b and it["state"] == st for it in s["items"])
            for b, st in (
                (blk_bid, "blocked"), (wrk_bid, "working"), (done_bid, "done"),
                (idle0_bid, "idle"), (idle1_bid, "idle"), (unk_bid, "unknown"),
                (err_bid, "error"), (stall_bid, "working"),
            )
        ))

        def message_vt_region(scheme):
            self.agent_call(panel, "set_theme", {"scheme": scheme})
            self.agent_call(panel, "refresh")
            vt = self.agent_call(panel, "format", {"format": "vt"})["content"]
            lines = vt.splitlines()
            msg_idx = next(i for i, ln in enumerate(lines) if "Message" in re.sub(r"\x1b\[[0-9;]*m", "", ln))
            # Include the divider row directly above "Message", exclude the bottom footer bar row.
            return "\n".join(lines[max(0, msg_idx - 1):-1])

        hex_re = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
        dark_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;(?:9|10|11|12|13|14)m")
        light_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;[1-6]m")

        # Responsive tiers + zero hardcoded RGB in Message across Dark & Light.
        self.agent_call(panel, "select", {"block_id": blk_bid})
        self.wait(lambda: any("18 passed" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == blk_bid)))
        for cols, rows in ((34, 18), (50, 18), (80, 24), (120, 36)):
            self.agent_call(panel, "resize", {"columns": cols, "rows": rows})
            cap = self.rex("capture", "-b", panel, "--trim", raw=True)
            msg = cap.split("Message", 1)[1]
            self.assertIn("Allow Bash: git push?", msg, f"{cols}x{rows}:\n{cap}")
            self.assertIn("Enter", msg, f"{cols}x{rows}:\n{cap}")
            self.assertNotIn("Type a message", msg)

        # Detail toggle `d` at 50x18 keeps BOTH sticky Hero and block_id visible.
        self.agent_call(panel, "resize", {"columns": 50, "rows": 18})
        self.agent_call(panel, "toggle_detail")
        cap_det = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("Allow Bash: git push?", cap_det)
        self.assertIn(blk_bid, cap_det)
        self.agent_call(panel, "toggle_detail")

        # Default "auto" adapts TrueColor Dark <-> Light; "ansi" emits zero hardcoded RGB across states.
        self.agent_call(panel, "resize", {"columns": 80, "rows": 24})
        self.assertIn("48;2;7;9;15", message_vt_region("dark"))
        self.assertIn("48;2;247;249;253", message_vt_region("light"))
        self.agent_call(panel, "set_scheme", {"scheme": "ansi"})
        for bid in (blk_bid, wrk_bid, done_bid, err_bid):
            self.agent_call(panel, "select", {"block_id": bid})
            vt_d = message_vt_region("dark")
            vt_l = message_vt_region("light")
            self.assertIsNone(hex_re.search(vt_d), f"RGB leaked in dark Message for {bid}: {vt_d!r}")
            self.assertIsNone(hex_re.search(vt_l), f"RGB leaked in light Message for {bid}: {vt_l!r}")
            self.assertIsNotNone(dark_ansi_re.search(vt_d), f"missing dark ANSI 9-14 for {bid}: {vt_d!r}")
            self.assertIsNotNone(light_ansi_re.search(vt_l), f"missing light ANSI 1-6 for {bid}: {vt_l!r}")
            self.assertNotEqual(vt_d, vt_l)

        # Working with OSC 7501 progress renders meter & %, without polluting milestones.
        self.agent_call(panel, "select", {"block_id": wrk_bid})
        self.wait(lambda: (
            lambda it: it["digest"]["current"].get("progress") is not None and any("tests/acceptance.py" in m["text"] for m in it["digest"]["milestones"])
        )(next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid)))
        wrk_snap = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid)
        self.assertEqual(wrk_snap["digest"]["current"]["progress"]["pct"], 45)
        self.assertEqual(wrk_snap.get("subproc"), "sleep")
        self.assertFalse(any("Progress 45%" in m["text"] for m in wrk_snap["digest"]["milestones"]))
        cap_wrk = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("45%", cap_wrk)
        self.assertIn("━", cap_wrk)

        # Regression #1: mid-turn OSC 7501 working update (bare invalidation event) must NOT wipe milestones.
        wrk_bump.write_text("go")
        self.wait(lambda: next(it["digest"]["current"].get("progress", {}).get("pct") for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid) == 75)
        wrk_snap2 = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid)
        self.assertTrue(any("tests/acceptance.py" in m["text"] for m in wrk_snap2["digest"]["milestones"]), wrk_snap2["digest"]["milestones"])

        # Regression #3: child subprocess detail clears once child exits.
        subproc_go.write_text("go")
        self.wait(lambda: next(it.get("subproc") for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid) is None)
        wrk_snap3 = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == wrk_bid)
        self.assertIsNone(wrk_snap3["digest"]["current"].get("detail"))

        # Done unread -> review cue; after dismiss -> calm without unread cue.
        self.agent_call(panel, "select", {"block_id": done_bid})
        cap_done_u = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("DONE · unread", cap_done_u)
        self.assertIn("Enter ↵ review", cap_done_u)
        self.assertTrue(self.agent_call(panel, "dismiss", {"block_id": done_bid})["ok"])
        cap_done_r = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertNotIn("unread", cap_done_r)
        self.assertNotIn("Enter ↵ review", cap_done_r)

        # Idle (empty & L1 msg) and Unknown edge states.
        self.agent_call(panel, "select", {"block_id": idle0_bid})
        cap_idle0 = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("○ IDLE", cap_idle0)
        self.assertIn("Ready — waiting for prompt", cap_idle0)
        self.assertNotIn("Completed · 0", cap_idle0)

        self.agent_call(panel, "select", {"block_id": idle1_bid})
        cap_idle1 = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("○ IDLE", cap_idle1)
        self.assertIn("Awaiting input", cap_idle1)

        self.agent_call(panel, "select", {"block_id": unk_bid})
        self.wait(lambda: any("notes.md" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == unk_bid)))
        cap_unk = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("? UNKNOWN", cap_unk)
        self.assertIn("⚙ 1 tool", cap_unk)
        self.agent_call(panel, "toggle_expand")
        cap_unk_exp = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("notes.md", cap_unk_exp)
        self.agent_call(panel, "toggle_expand")

        # Closed-pane retained exited error shows `x Dismiss` instead of `↵ Enter`.
        self.rex("window", "close", "-s", self.sid, err_wid, raw=True)
        self.wait_agents(panel, lambda s: any(
            it["block_id"] == err_bid and it["exited"] and not it["pane_alive"] for it in s["items"]
        ))
        self.agent_call(panel, "select", {"block_id": err_bid})
        err_item = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == err_bid)
        self.assertEqual(err_item["digest"]["attention"]["handoff"], "dismiss")
        cap_err = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("x Dismiss", cap_err)
        self.assertNotIn("↵ Enter", cap_err)

        # Real silent-stall detection on live timer (fast 1s quiet / 2s stall in this test) + 0s recovery.
        self.agent_call(panel, "select", {"block_id": stall_bid})
        self.wait(lambda: next(it["digest"]["freshness"]["status"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == stall_bid) == "stalled", timeout=8)
        cap_stall = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("STALLED ·", cap_stall)
        self.assertIn("No output for", cap_stall)
        self.assertIn("Enter", cap_stall)
        stall_go.write_text("go")
        self.wait(lambda: next(it["digest"]["freshness"]["status"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == stall_bid) == "live", timeout=6)

        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_cross_cli_structural_equivalence_and_zero_cli_branches(self):
        # 1. Static guard: render_message in rexue_agents.lua must contain ZERO per-CLI name branches.
        agents_src = (ROOT / "rexue_agents.lua").read_text()
        m = re.search(r"local function render_message\(.*?\nend\n\nlocal function render_help\(", agents_src, re.S)
        self.assertIsNotNone(m, "render_message function not found")
        rm_body = m.group(0)
        for cli_name in ("claude", "codex", "agy", "pi", "opencode", "grok"):
            self.assertIsNone(re.search(rf'["\']{cli_name}["\']', rm_body), f"per-CLI branch {cli_name!r} found in render_message")

        # 2. All 6 CLIs emit the SAME canonical trajectory in their own native terminal formats.
        # Masking header agent/tab/source + HH:MM timestamps must produce 100% identical Message skeletons!
        q_b64 = base64.b64encode(b"Allow Bash: git push origin main?").decode()
        native_frames = {
            "claude": (
                "╭─ Claude Code v2.1 ────────────────────────╮\r\n"
                "│ ~/projects/app                            │\r\n"
                "╰───────────────────────────────────────────╯\r\n"
                "⏺ Bash(pytest tests/acceptance.py)\r\n"
                "  ⎿  18 passed, 0 failed\r\n"
                "All tests are green. 已验证所有变更。\r\n"
                "Allow Bash: git push origin main?\r\n"
                "1. Allow once\r\n2. Allow session\r\n3. Deny\r\n"
                "────────────────────────────────────────────\r\n> \r\n"
                "? for shortcuts · shift+tab · ctrl+c\r\n"
            ),
            "codex": (
                "• Ran pytest tests/acceptance.py\r\n"
                "  └ 18 passed, 0 failed\r\n"
                "All tests are green. 已验证所有变更。\r\n"
                "Allow Bash: git push origin main?\r\n"
                "1. Allow once\r\n2. Allow session\r\n3. Deny\r\n"
                "› Ask Codex to do anything\r\n"
                "tab to queue · 100% context left\r\n"
            ),
            "agy": (
                "▸ Running command: pytest tests/acceptance.py\r\n"
                "  18 passed, 0 failed\r\n"
                "All tests are green. 已验证所有变更。\r\n"
                "Allow Bash: git push origin main?\r\n"
                "1. Allow once\r\n2. Allow session\r\n3. Deny\r\n"
                "────────────────────────────────────────────\r\n"
                "> \r\n"
                "──── ctx 29% ────\r\n"
                "● Swarm(3 working)\r\n"
                "● Agent(verifier)\r\n"
                "󰉋 ~/projects/app | main | ● working\r\n"
            ),
            "pi": (
                "  ▎ run tests\r\n"
                "  ┃ ✓ bash\r\n"
                "  ┃ $ pytest tests/acceptance.py\r\n"
                "  ┃ 18 passed, 0 failed\r\n"
                "  All tests are green. 已验证所有变更。\r\n"
                "  Allow Bash: git push origin main?\r\n"
                "  1. Allow once\r\n  2. Allow session\r\n  3. Deny\r\n"
                "────────────────────────────────────────────\r\n  ❯\r\n"
                "  GPT-6.3 Astra · ChatGPT | In:0 | Out:0\r\n"
            ),
            "opencode": (
                "┃ Bash pytest tests/acceptance.py\r\n"
                "  18 passed, 0 failed\r\n"
                "All tests are green. 已验证所有变更。\r\n"
                "Allow Bash: git push origin main?\r\n"
                "1. Allow once\r\n2. Allow session\r\n3. Deny\r\n"
                "┃ Ask anything…\r\n"
                "⊙ 3 MCP /mcps\r\n"
            ),
            "grok": (
                "$ pytest tests/acceptance.py\r\n"
                "18 passed, 0 failed\r\n"
                "All tests are green. 已验证所有变更。\r\n"
                "Allow Bash: git push origin main?\r\n"
                "1. Allow once\r\n2. Allow session\r\n3. Deny\r\n"
                "grok-1.0.116 · build auto · ctrl+c\r\n"
            ),
        }

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        bids = {}
        for cli_name, frame in native_frames.items():
            script = self.make_fake_cli(
                cli_name,
                "import sys, time\n"
                "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
                f"sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app={cli_name}:msg={q_b64}\\x1b\\\\')\n"
                f"sys.stdout.write({frame!r})\n"
                "sys.stdout.flush()\n"
                "time.sleep(60)\n",
                f"eq_{cli_name}",
            )
            _, bids[cli_name] = self.open_agent_pane(f"eq-{cli_name}", script)

        self.wait_agents(panel, lambda s: len(s["items"]) == 6 and all(it["source"] == "L1" for it in s["items"]))

        def masked_message_body(cli_name, cols, rows):
            self.agent_call(panel, "resize", {"columns": cols, "rows": rows})
            self.agent_call(panel, "select", {"block_id": bids[cli_name]})
            self.wait(lambda: any(
                b.get("type") == "assistant_reply" and "已验证所有变更" in b.get("text", "")
                for b in next(it["digest"]["blocks"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bids[cli_name])
            ))
            cap = self.rex("capture", "-b", panel, "--trim", raw=True)
            lines = cap.split("Message", 1)[1].splitlines()[1:-1]  # strip header (has #N <cli>) and footer
            # Mask HH:MM timestamps & right-aligned age (incl. variable padding between "just now" and "1s ago")
            cleaned = [re.sub(r"\b\d{2}:\d{2}\b", "HH:MM", re.sub(r"\s+(?:just now|\d+[smhd] ago)\s*$", " AGE", ln)).rstrip() for ln in lines]
            return "\n".join(cleaned)

        for cols, rows in ((50, 18), (80, 24), (120, 36)):
            rendered = {cli: masked_message_body(cli, cols, rows) for cli in native_frames}
            ref = rendered["claude"]
            self.assertIn("Allow Bash: git push origin main?", ref)
            self.assertIn("Enter", ref)
            self.assertNotIn("Swarm", ref)
            for cli, body in rendered.items():
                self.assertEqual(body, ref, f"Cross-CLI mismatch for {cli} @ {cols}x{rows}:\n--- {cli} ---\n{body}\n--- claude ---\n{ref}")

        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_same_cwd_two_pane_isolation_and_read_only_scroll_expand(self):
        # 1. Same-CWD 2-pane isolation: 2 claude panes in self.main; only pane A has PID+CWD session file.
        def enc_cwd(p):
            return re.sub(r"[^A-Za-z0-9]", "-", str(p))

        cli_a = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Reading a1.lua\\r\\n⏺ Reading a2.lua\\r\\n⏺ Reading a3.lua\\r\\n')\n"
            "sys.stdout.write('⏺ Editing step1.lua\\r\\n⏺ Editing step2.lua\\r\\n⏺ Editing step3.lua\\r\\n')\n"
            "sys.stdout.write('⏺ Editing alpha.lua\\r\\n')\n"
            "sys.stdout.write('⏺ Bash(pytest tests/alpha.py)\\r\\n  ⎿  6 passed\\r\\n')\n"
            "sys.stdout.write('Alpha pane finished checking all files. 已完成第一部分验证。\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "iso_a")
        cli_b = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Editing beta.lua\\r\\n')\n"
            "sys.stdout.write('Beta pane working independently. 独立任务运行中。\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "iso_b")

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 24})
        _, bid_a = self.open_agent_pane("iso-a", cli_a, cwd=self.main)
        _, bid_b = self.open_agent_pane("iso-b", cli_b, cwd=self.main)
        snap = self.wait_agents(panel, lambda s: len(s["items"]) == 2 and all(it["source"] == "L1" for it in s["items"]))
        pid_a = next(it["pid"] for it in snap["items"] if it["block_id"] == bid_a)

        # Create PID-bound JSONL store ONLY for pane A, plus a decoy JSONL in the same project dir.
        proj_dir = self.home / ".claude" / "projects" / enc_cwd(self.main)
        sess_dir = self.home / ".claude" / "sessions"
        proj_dir.mkdir(parents=True, exist_ok=True)
        sess_dir.mkdir(parents=True, exist_ok=True)
        (sess_dir / f"{pid_a}.json").write_text(json.dumps({
            "pid": pid_a, "sessionId": "sess-alpha-1", "cwd": str(self.main),
        }))
        (proj_dir / "sess-alpha-1.jsonl").write_text(
            json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Edit", "input": {"file_path": "from_jsonl_alpha.lua"}}]}} ) + "\n"
        )
        (proj_dir / "decoy-sess.jsonl").write_text(
            json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t9", "name": "Edit", "input": {"file_path": "DECOY_LEAK.lua"}}]}} ) + "\n"
        )

        # Select A -> binds hybrid_jsonl, sees from_jsonl_alpha.lua + alpha.lua, zero beta/DECOY.
        self.agent_call(panel, "select", {"block_id": bid_a})
        self.wait(lambda: next(it["digest"]["meta"]["stream_source"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bid_a) == "hybrid_jsonl")
        snap_a = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bid_a)
        a_blob = json.dumps(snap_a["digest"]["blocks"])
        self.assertIn("from_jsonl_alpha.lua", a_blob)
        self.assertIn("alpha.lua", a_blob)
        self.assertNotIn("beta.lua", a_blob)
        self.assertNotIn("DECOY_LEAK.lua", a_blob)

        # Select B (no PID session file) -> strict fail-closed to TUI, zero alpha/DECOY leakage.
        self.agent_call(panel, "select", {"block_id": bid_b})
        self.wait(lambda: any("beta.lua" in json.dumps(b) for b in next(it["digest"]["blocks"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bid_b)))
        snap_b = next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bid_b)
        self.assertEqual(snap_b["digest"]["meta"]["stream_source"], "tui")
        b_blob = json.dumps(snap_b["digest"]["blocks"])
        self.assertIn("beta.lua", b_blob)
        self.assertNotIn("from_jsonl_alpha.lua", b_blob)
        self.assertNotIn("DECOY_LEAK.lua", b_blob)
        self.assertNotIn("alpha.lua", b_blob)

        # 2. Read-only scroll (`[`, `]`, PgUp, PgDn), expand (`e`), and Esc cascade in text mode.
        self.agent_call(panel, "select", {"block_id": bid_a})
        self.agent_call(panel, "resize", {"columns": 76, "rows": 13})
        self.rex("send-key", "-b", panel, "e", raw=True)
        self.wait(lambda: (
            self.rex("capture", "-b", panel, "--trim", raw=True),
            self.agent_call(panel, "snapshot")["msg_expanded"] is True
            and self.agent_call(panel, "snapshot")["msg_max_scroll"] > 0,
        )[1])
        cap_exp = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("DETAIL", cap_exp)

        self.rex("send-key", "-b", panel, "[", raw=True)
        self.wait(lambda: self.agent_call(panel, "snapshot")["msg_scrolled"] is True)
        cap_scr = self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]
        self.assertIn("SCROLL", cap_scr)
        self.rex("send-key", "-b", panel, "]", raw=True)
        self.wait(lambda: self.agent_call(panel, "snapshot")["msg_scrolled"] is False)
        self.rex("send-key", "-b", panel, "[", raw=True)
        self.wait(lambda: self.agent_call(panel, "snapshot")["msg_scrolled"] is True)

        # Esc resets scroll + expand first (without closing detail or panel).
        self.rex("send-key", "-b", panel, "Escape", raw=True)
        self.wait(lambda: (lambda s: not s["msg_scrolled"] and not s["msg_expanded"])(self.agent_call(panel, "snapshot")))

        self.rex("block", "close", "-s", self.sid, panel, raw=True)

        # 3. Kitty terminal floating Agents (All) forwards `e`, `[`, `]`, PgUp/PgDn and Esc cascade!
        self.install_test_bees()
        kpanel = self.invoke(action="agents_all", bid=self.bid)["created"]
        kpbid = kpanel["block_id"]
        self.wait(lambda: len(self.agents_controllers()) == 1)
        ctrl = self.agents_controllers()[0]
        self.agent_call(ctrl, "set_message_mode", {"mode": "steps"})
        self.wait(lambda: len(self.agent_call(ctrl, "snapshot")["items"]) == 2)
        self.agent_call(ctrl, "select", {"block_id": bid_a})
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": kpbid, "method": "resize", "args": {"columns": 76, "rows": 13},
        }), raw=True)
        self.wait(lambda: self.agent_call(ctrl, "snapshot")["height"] == 13)
        self.rex("send-key", "-s", self.sid, "-b", kpbid, "e", raw=True)
        self.wait(lambda: (lambda s: s["msg_expanded"] is True and s["msg_max_scroll"] > 0)(self.agent_call(ctrl, "snapshot")))
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": kpbid, "method": "write", "args": {"data": "\x1b[5~"},
        }), raw=True)
        self.wait(lambda: self.agent_call(ctrl, "snapshot")["msg_scrolled"] is True)
        # First Esc in Kitty floating Agents (All) resets scroll/expand and MUST keep float open!
        self.rex("send-key", "-s", self.sid, "-b", kpbid, "Escape", raw=True)
        self.wait(lambda: (lambda s: not s["msg_scrolled"] and not s["msg_expanded"])(self.agent_call(ctrl, "snapshot")))
        self.assertEqual(len(self.agents_controllers()), 1)
        # Second Esc closes floating Agents (All) cleanly.
        self.rex("send-key", "-s", self.sid, "-b", kpbid, "Escape", raw=True)
        self.wait(lambda: not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_message_progress_follows_the_active_tool(self):
        cli = self.make_fake_cli("pi",
            "import sys\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=pi:progress=45\\x1b\\\\')\n"
            "print('  │ ● Bash make setup\\n  │ ● Bash make test', flush=True)\n"
            "sys.stdin.readline()\n")
        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 30})
        _, bid = self.open_agent_pane("parallel", cli)
        self.wait_agents(panel, lambda s: any(it["block_id"] == bid for it in s["items"]))
        self.agent_call(panel, "select", {"block_id": bid})

        def message():
            return self.rex("capture", "-b", panel, "--trim", raw=True).partition("Message")[2]

        self.wait(lambda: "⚙ 2 tools" in message() and "45%" in message())
        self.assertIn("━", message())
        self.agent_call(panel, "toggle_expand")
        self.wait(lambda: "make test" in message() and "45%" in message())
        rows = message().splitlines()
        setup = next(i for i, row in enumerate(rows) if "make setup" in row)
        test = next(i for i, row in enumerate(rows) if "make test" in row)
        self.assertEqual(test, setup + 1, rows)
        self.assertNotIn("45%", rows[setup])
        self.assertIn("45%", rows[test])
        self.assertIn("━", rows[test + 1])
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_message_distinguishes_paired_standalone_and_pinned_errors(self):
        prefix = "Error: unable to finish processing output for "
        pinned, independent = prefix + "first.txt", prefix + "second.txt"
        cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            f"sys.stdout.write('{self.osc7501('done', app='codex')}')\n"
            "print('• Ran make\\n  └ Error: build failed\\n• Edited main.c\\n• Ran make\\n  └ 10 passed', flush=True)\n"
            "sys.stdin.readline()\n"
            f"sys.stdout.write('{self.osc7501('error', app='codex', msg=pinned)}')\n"
            f"print('{pinned}\\n{independent}', flush=True)\n"
            "time.sleep(60)\n")
        _, bid = self.open_agent_pane("paired-errors", cli)
        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})

        def message():
            return self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]

        self.wait_agents(panel, lambda s: any(it["block_id"] == bid and it["state"] == "done"
                                              and len(it["digest"]["blocks"]) >= 4 for it in s["items"]))
        for columns in (50, 54, 80):
            self.agent_call(panel, "resize", {"columns": columns, "rows": 38})
            # Default collapsed mode: summary shows 3 tools (2✓ 1✕) and NEVER hides failed tool error.
            cap = message()
            self.assertEqual(cap.count("Error: build failed"), 1, cap)
            self.assertIn("2✓", cap)
            self.assertIn("1✕", cap)
            # Expanded mode (`e`): shows both Bash make calls, Edit main.c, and deduplicated paired error.
            self.agent_call(panel, "toggle_expand")
            cap_exp = message()
            self.assertEqual(cap_exp.count("Error: build failed"), 1, cap_exp)
            self.assertEqual(cap_exp.count("Bash make"), 2, cap_exp)
            self.assertIn("Edit main.c", cap_exp)
            self.agent_call(panel, "toggle_expand")
        # Error IDs are derived from a short prefix. A different suffix must stay visible.
        self.rex("send-key", "-b", bid, "Enter", raw=True)
        self.wait_agents(panel, lambda s: any(it["block_id"] == bid and it["state"] == "error"
                                              and any(b.get("title") == independent for b in it["digest"]["blocks"])
                                              for it in s["items"]))
        cap = message()
        self.assertIn("┃ " + pinned, cap)
        self.assertEqual(cap.count(pinned), 1, cap)
        self.assertEqual(cap.count(independent), 1, cap)
        self.assertEqual(cap.count("Error: build failed"), 1, cap)
        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_review_regressions_isolation_prompts_order_errors_scroll_and_width(self):
        # Covers review items #1, #4, #6, #7, #8, #9, #10 end-to-end on private Rex server.
        def enc_cwd(p):
            return re.sub(r"[^A-Za-z0-9]", "-", str(p))

        # --- #1: Claude session repoint (A -> B), normal switch, same-block PID change, CLI switch (claude -> codex) ---
        sw_flag = self.home / "p1_switch"
        codex_target = self.make_fake_cli("codex",
            "import os, sys, time\n"
            f"sw = {str(sw_flag)!r}\n"
            "while open(sw).read().strip() != 'repaint': time.sleep(0.03)\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=codex\\x1b\\\\')\n"
            "sys.stdout.write('• Editing switched_codex.lua\\r\\n')\n"
            "sys.stdout.write('Codex took over this pane cleanly.\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r1_codex")
        claude_v2 = self.make_fake_cli("claude",
            "import os, sys, time\n"
            f"sw = {str(sw_flag)!r}\n"
            f"codex_bin = {str(codex_target)!r}\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code:msg=Q2xhdWRlIHN0YXR1cw==\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Editing new_pid_file.lua\\r\\n')\n"
            "sys.stdout.write('Fresh Claude PID reply.\\r\\n')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(sw) or open(sw).read().strip() != 'codex': time.sleep(0.03)\n"
            "os.execv(codex_bin, [codex_bin])\n", "r1_claude2")
        # Launch claude_v1 directly; on 'pid2' it hands the TTY foreground pgrp to child claude_v2 (direct PID swap
        # with no intermediate shell tick!), and on 'codex' claude_v2 execs codex (direct CLI swap!).
        claude_v1 = self.make_fake_cli("claude",
            "import os, signal, subprocess, sys, time\n"
            f"sw = {str(sw_flag)!r}\n"
            f"v2 = {str(claude_v2)!r}\n"
            "signal.signal(signal.SIGTTOU, signal.SIG_IGN)\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Editing initial_a.lua\\r\\n')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(sw) or open(sw).read().strip() != 'clear': time.sleep(0.03)\n"
            "sys.stdout.write('\\x1b[2J\\x1b[H⏺ Editing later.lua\\r\\n')\n"
            "sys.stdout.flush()\n"
            "sys.stdin.readline()\n"
            "print('\\x1b[2J\\x1b[H⏺ Editing fresh_b.lua', flush=True)\n"
            "while open(sw).read().strip() != 'pid2': time.sleep(0.03)\n"
            "p = subprocess.Popen([v2], preexec_fn=os.setpgrp)\n"
            "try:\n"
            "    os.tcsetpgrp(0, p.pid)\n"
            "except OSError:\n"
            "    pass\n"
            "p.wait()\n", "r1_claude1")
        _, p1_bid = self.open_agent_pane("r1-pane", claude_v1, cwd=self.main)
        p2_cli = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=idle:app=pi\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r1_other")
        _, p2_bid = self.open_agent_pane("r1-other", p2_cli)

        # --- #4: Pure L3 permission prompt (no OSC 7501) ---
        l3_perm_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('Do you want to allow this command?\\n1. Yes\\n2. Allow always\\n3. No\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r4_l3_perm")
        _, l3p_bid = self.open_agent_pane("r4-l3p", l3_perm_cli)

        # --- #6: Repeated same-name/same-target calls (make fail -> Edit main.c -> make ok) ---
        rep_go = self.home / "r6_step"
        rep_cli = self.make_fake_cli("claude",
            "import os, sys, time\n"
            f"go = {str(rep_go)!r}\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Bash(make)\\r\\n  ⎿  Error: build failed\\r\\n')\n"
            "sys.stdout.flush()\n"
            "while not os.path.exists(go): time.sleep(0.02)\n"
            "sys.stdout.write('⏺ Editing main.c\\r\\n⏺ Bash(make)\\r\\n  ⎿  All 8 tests passed\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r6_rep")
        _, rep_bid = self.open_agent_pane("r6-rep", rep_cli)

        # --- #7: Non-pinned independent error_block under L1 done ---
        err_done_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=done:app=claude-code:msg=Q29uZmlnIHVwZGF0ZWQ=\\x1b\\\\')\n"
            "sys.stdout.write('⏺ Editing config.lua\\r\\nUpdated config safely.\\r\\nError: out of disk space\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r7_done_err")
        _, ed_bid = self.open_agent_pane("r7-ed", err_done_cli)

        # --- #8: Default dwell must not let same-frame tool+result overtake pending reply ---
        ord_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "sys.stdout.write('I will now run the test suite.\\r\\n⏺ Bash(pytest)\\r\\n  ⎿  12 passed\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r8_ord")
        _, ord_bid = self.open_agent_pane("r8-ord", ord_cli)

        # --- #9: Expanded 8-line reply in exact 3-row viewport (offsets 0..5, line 8/8 reachable & monotonic) ---
        # 7 long tokens + FINAL_TAIL_MARKER wrap cleanly into exactly 8 lines at 47-col wrap width.
        long_reply = " ".join(f"SEG{i:02d}_alpha_beta_gamma_delta_word" for i in range(1, 8)) + " FINAL_TAIL_MARKER_LINE8"
        long_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=done:app=claude-code\\x1b\\\\')\n"
            f"sys.stdout.write({(long_reply + '\\r\\n')!r})\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r9_long")
        _, long_bid = self.open_agent_pane("r9-long", long_cli)

        # --- #10: 54-col panel with 53-col ASCII and wide CJK tool result ---
        ascii53 = "RES_" + ("X" * 49)  # 53 cols
        cjk_long = "中文超长结果输出校验无覆盖" * 3
        w54_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            f"sys.stdout.write('⏺ Bash(make test)\\r\\n  ⎿  {ascii53}\\r\\n')\n"
            f"sys.stdout.write('⏺ Bash(check cjk)\\r\\n  ⎿  {cjk_long}\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "r10_w54")
        _, w54_bid = self.open_agent_pane("r10-w54", w54_cli)

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 24})
        snap = self.wait_agents(panel, lambda s: len(s["items"]) == 8 and any(
            it["block_id"] == p1_bid and it["agent"] == "claude" and it["source"] == "L1" for it in s["items"]
        ) and any(
            it["block_id"] == l3p_bid and it["state"] == "blocked" and it["source"] == "L3" for it in s["items"]
        ))
        pid1 = next(it["pid"] for it in snap["items"] if it["block_id"] == p1_bid)

        def item(bid):
            return next(it for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == bid)

        def blocks(bid):
            return item(bid)["digest"]["blocks"]

        def message():
            return self.rex("capture", "-b", panel, "--trim", raw=True).split("Message", 1)[1]

        # Verify #1: session repoint A -> B, normal switch, PID change, CLI switch.
        proj_dir = self.home / ".claude" / "projects" / enc_cwd(self.main)
        sess_dir = self.home / ".claude" / "sessions"
        proj_dir.mkdir(parents=True, exist_ok=True)
        sess_dir.mkdir(parents=True, exist_ok=True)
        (proj_dir / "sess-A.jsonl").write_text(
            json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Private reply from Session A"}]}}) + "\n"
        )
        (proj_dir / "sess-B.jsonl").write_text(
            json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Private reply from Session B"}]}}) + "\n"
        )
        (sess_dir / f"{pid1}.json").write_text(json.dumps({"pid": pid1, "sessionId": "sess-A", "cwd": str(self.main)}))

        def pane_messages():
            return [b.get("text") or b.get("target") for b in blocks(p1_bid)]

        self.agent_call(panel, "select", {"block_id": p1_bid})
        self.wait(lambda: "Private reply from Session A" in pane_messages())
        # The first edit will no longer be on screen or in JSONL when we switch back.
        self.wait(lambda: "initial_a.lua" in pane_messages())
        sw_flag.write_text("clear")
        self.wait(lambda: "later.lua" in pane_messages())
        self.agent_call(panel, "select", {"block_id": p2_bid})
        self.agent_call(panel, "select", {"block_id": p1_bid})
        self.assertIn("initial_a.lua", pane_messages())

        # Repoint A -> B for the same PID/cwd. Drop both JSONL and off-screen history.
        (sess_dir / f"{pid1}.json").write_text(json.dumps({"pid": pid1, "sessionId": "sess-B", "cwd": str(self.main)}))
        self.wait(lambda: "Private reply from Session B" in pane_messages())
        bound = item(p1_bid)["digest"]
        self.assertEqual(bound["meta"]["bound_session_id"], "sess-B")
        self.assertNotIn("Private reply from Session A", json.dumps(bound))
        self.assertNotIn("initial_a.lua", json.dumps(bound))
        self.assertNotIn("later.lua", json.dumps(bound))
        self.agent_call(panel, "select", {"block_id": p2_bid})
        self.agent_call(panel, "select", {"block_id": p1_bid})
        self.assertEqual(pane_messages(), ["Private reply from Session B"])

        # Revoke the binding and repaint while unselected. On return the same sample
        # must discard Session B and keep the newly visible fallback frame.
        self.agent_call(panel, "select", {"block_id": p2_bid})
        session_path = sess_dir / f"{pid1}.json"
        session_path.unlink()
        self.rex("send-key", "-b", p1_bid, "Enter", raw=True)
        self.wait(lambda: "fresh_b.lua" in self.rex("capture", "-b", p1_bid, "--trim", raw=True))
        self.agent_call(panel, "select", {"block_id": p1_bid})
        self.assertEqual(pane_messages(), ["fresh_b.lua"])
        session_path.write_text(json.dumps({"pid": pid1, "sessionId": "sess-B", "cwd": str(self.main)}))
        self.wait(lambda: "Private reply from Session B" in pane_messages())

        # Replace the matched process without an intervening shell scan.
        sw_flag.write_text("pid2")
        self.wait_agents(panel, lambda s: any(
            it["block_id"] == p1_bid and it["agent"] == "claude" and it["pid"] != pid1
            and it["msg"] == "Claude status" for it in s["items"]
        ))
        self.wait(lambda: "Fresh Claude PID reply." in pane_messages())
        second = item(p1_bid)
        self.assertIsNone(second["digest"]["meta"].get("bound_session_id"))
        self.assertNotIn("Private reply from Session B", json.dumps(second))
        self.assertNotIn("fresh_b.lua", json.dumps(second))

        # exec keeps the PID. Force a sample before Codex repaints Claude's screen.
        sw_flag.write_text("codex")
        self.wait_agents(panel, lambda s: any(
            it["block_id"] == p1_bid and it["agent"] == "codex" and it["pid"] == second["pid"] for it in s["items"]
        ))
        before_repaint = item(p1_bid)
        self.assertEqual(before_repaint["digest"]["blocks"], [])
        self.assertNotIn("Claude status", json.dumps(before_repaint))
        sw_flag.write_text("repaint")
        self.wait(lambda: "Codex took over this pane cleanly." in pane_messages())
        codex = json.dumps(item(p1_bid))
        self.assertIn("switched_codex.lua", codex)
        self.assertNotIn("Fresh Claude PID reply.", codex)
        self.assertNotIn("new_pid_file.lua", codex)
        self.assertNotIn("Private reply from Session B", codex)

        # Verify #4: pure L3 permission prompt shows real question, not "2. Allow always".
        self.agent_call(panel, "select", {"block_id": l3p_bid})
        question = "Do you want to allow this command?"
        self.wait(lambda: question in message())
        prompt = item(l3p_bid)
        self.assertEqual(prompt["msg"], question)
        self.assertEqual(prompt["digest"]["attention"]["card"]["question"], question)
        self.assertEqual(prompt["digest"]["attention"]["card"]["options"], ["1. Yes", "2. Allow always", "3. No"])
        self.assertEqual(next(ln.strip() for ln in message().splitlines() if ln.strip().startswith("┃")), "┃ " + question)

        # Verify #6: repeated make fail -> Edit main.c -> make ok in digest, collapsed summary+error, and expanded Message.
        self.agent_call(panel, "select", {"block_id": rep_bid})
        self.wait(lambda: any(b["type"] == "tool_call" and b["target"] == "make" and b["status"] == "fail"
                              for b in blocks(rep_bid)))
        rep_go.write_text("go")
        self.wait(lambda: sum(b["type"] == "tool_call" for b in blocks(rep_bid)) >= 3)
        rep_tools = [b for b in blocks(rep_bid) if b["type"] == "tool_call"]
        self.assertEqual([(b["name"], b["target"], b["status"]) for b in rep_tools],
                         [("Bash", "make", "fail"), ("Edit", "main.c", "ok"), ("Bash", "make", "ok")])
        cap_rep_collapsed = message()
        self.assertIn("⚙ 3 tools", cap_rep_collapsed)
        self.assertIn("2✓", cap_rep_collapsed)
        self.assertIn("1✕", cap_rep_collapsed)
        self.assertIn("Error: build failed", cap_rep_collapsed)
        self.agent_call(panel, "toggle_expand")
        cap_rep = message().splitlines()
        i_fail = next(i for i, ln in enumerate(cap_rep) if "✕" in ln and "Bash make" in ln)
        i_edit = next(i for i, ln in enumerate(cap_rep) if "✓" in ln and "Edit main.c" in ln)
        i_ok = next(i for i, ln in enumerate(cap_rep) if "✓" in ln and "Bash make" in ln)
        self.assertLess(i_fail, i_edit)
        self.assertLess(i_edit, i_ok)
        self.agent_call(panel, "toggle_expand")

        # Verify #7: non-pinned independent error_block renders in Message under L1 done.
        self.agent_call(panel, "select", {"block_id": ed_bid})
        self.wait(lambda: any(b["type"] == "error_block" and "out of disk space" in b["title"] for b in blocks(ed_bid)))
        cap_ed = message()
        self.assertIn("Error: out of disk space", cap_ed)
        self.assertIn("Updated config safely.", cap_ed)

        # Verify #8: default dwell renders the reply before the subsequent tool and result.
        self.agent_call(panel, "select", {"block_id": ord_bid})
        self.wait(lambda: any(b["type"] == "tool_call" and b["target"] == "pytest" for b in blocks(ord_bid)))
        self.assertEqual([b["type"] for b in blocks(ord_bid)], ["assistant_reply", "tool_call"])
        cap_ord_collapsed = message()
        self.assertIn("I will now run the test suite.", cap_ord_collapsed)
        self.assertIn("⚙ 1 tool", cap_ord_collapsed)
        self.agent_call(panel, "toggle_expand")
        cap_ord = message()
        self.assertLess(cap_ord.index("I will now run the test suite."), cap_ord.index("Bash pytest"), cap_ord)
        self.assertIn("12 passed", cap_ord)
        self.agent_call(panel, "toggle_expand")

        # Verify #9: expanded 8-line reply in 3-row viewport reaches final line (8/8) & scrolls monotonically to line 1.
        self.agent_call(panel, "select", {"block_id": long_bid})
        self.agent_call(panel, "dismiss", {"block_id": long_bid})  # clear unread so full 3 rows go to stream
        self.wait(lambda: "FINAL_TAIL_MARKER" in json.dumps(blocks(long_bid)))
        # 50x11 gives board=10, header=2, roster=3 and three stream rows.
        self.agent_call(panel, "resize", {"columns": 50, "rows": 11})
        self.agent_call(panel, "toggle_expand")
        self.assertIn("FINAL_TAIL_MARKER", message())
        self.assertEqual(self.agent_call(panel, "snapshot")["msg_max_scroll"], 5)
        for offset in range(6):
            cap = message()
            reply_lines = [ln for ln in cap.splitlines() if "│ " in ln]
            self.assertEqual(len(reply_lines), 3, cap)
            self.assertIn(f"SEG{6 - offset:02d}", reply_lines[0], cap)
            if offset < 5:
                self.agent_call(panel, "scroll_message", {"delta": 1})
        self.agent_call(panel, "scroll_message", {"delta": -5})
        self.assertIn("FINAL_TAIL_MARKER", message())
        # Reflowing the same reply past eight lines must keep its last line accessible.
        self.agent_call(panel, "resize", {"columns": 34, "rows": 11})
        self.assertIn("LINE8", message())
        self.assertGreater(self.agent_call(panel, "snapshot")["msg_max_scroll"], 5)
        self.agent_call(panel, "toggle_expand")

        # Verify #10: 54-col panel with 53-col ASCII & wide CJK tool result never overwrites status/verb/target (expanded).
        self.agent_call(panel, "resize", {"columns": 54, "rows": 48})
        self.agent_call(panel, "select", {"block_id": w54_bid})
        self.wait(lambda: any(b["type"] == "tool_call" and b["target"] == "check cjk" for b in blocks(w54_bid)))
        self.agent_call(panel, "toggle_expand")
        cap_w54 = message()
        self.assertNotIn("\ufffd", cap_w54)
        make_ln = next(ln for ln in cap_w54.splitlines() if "make test" in ln)
        cjk_ln = next(ln for ln in cap_w54.splitlines() if "check cjk" in ln)
        self.assertRegex(make_ln, r"^\s*✓\s+Bash\s+make test\s+RES_X+…$", make_ln)
        self.assertRegex(cjk_ln, r"^\s*✓\s+Bash\s+check cjk\s+中文.+…$", cjk_ln)
        self.agent_call(panel, "toggle_expand")

        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_o1_sampling_idle_redraw_and_cleanup(self):
        # Trace wrapper was installed in before_server_start so no mid-test config reload interrupts the plugin.
        trace_file = self.format_trace_file

        bg_cli = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\')\n"
            "sys.stdout.write('→ read src/bg.lua\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "o1_bg")
        bg_l3_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('• Inspecting bg_l3.lua\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "o1_bg_l3")
        flag = self.home / "o1_mode"
        flag.write_text("steady")
        sel_cli = self.make_fake_cli("agy",
            "import os, sys, time\n"
            f"flag = {str(flag)!r}\n"
            "spins = ['⠋','⠙','⠹','⠸','⠼','⠴','⠦','⠧','⠇','⠏']\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J')\n"
            "sys.stdout.write('\\x1b]7501;state=blocked:kind=permission:app=antigravity\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            "n = 0\n"
            "while True:\n"
            "    mode = open(flag).read().strip() if os.path.exists(flag) else 'steady'\n"
            "    sp = spins[n % len(spins)]\n"
            "    if mode == 'done':\n"
            "        sys.stdout.write('\\x1b]7501;state=done:app=antigravity:msg=RmluaXNoZWQ=\\x1b\\\\')\n"
            "        sys.stdout.write('\\x1b[H\\x1b[2J▸ Reading steady_step.lua\\r\\nDone! All green\\r\\n')\n"
            "        sys.stdout.flush()\n"
            "        time.sleep(60)\n"
            "        break\n"
            "    else:\n"
            "        sys.stdout.write('\\x1b[H\\x1b[2J')\n"
            "        for ch in ('a', 'b', 'c', 'd'):\n"
            "            sys.stdout.write(f'▸ Reading step_{ch}.lua\\r\\n')\n"
            "        sys.stdout.write(f'▸ Reading steady_step.lua\\r\\n{sp} Thinking... ({n*0.04:.1f}s)\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    n += 1\n"
            "    time.sleep(0.04)\n", "o1_sel")

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "set_message_mode", {"mode": "steps"})
        self.agent_call(panel, "resize", {"columns": 80, "rows": 28})
        bg_l1_bids = []
        for i in range(5):
            _, bid = self.open_agent_pane(f"bg-{i}", bg_cli)
            bg_l1_bids.append(bid)
        _, bg_l3_bid = self.open_agent_pane("bg-l3", bg_l3_cli)
        sel_wid, sel_bid = self.open_agent_pane("sel-agy", sel_cli)

        self.wait_agents(panel, lambda s: len(s["items"]) == 7)
        self.assertTrue(self.agent_call(panel, "select", {"block_id": sel_bid})["ok"])
        self.wait(lambda: any("steady_step.lua" in st for st in
                              next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == sel_bid)))

        # Keep the spinner-only trace inside the stats window so every traced call is counted.
        s0 = self.agent_call(panel, "snapshot")["stats"]
        trace_file.write_text("")
        time.sleep(1.8)
        traced_ids = [ln.strip() for ln in trace_file.read_text().splitlines() if ln.strip()]
        s1 = self.agent_call(panel, "snapshot")["stats"]
        self.assertEqual(s1["live_format_other"], 0)
        self.assertGreaterEqual(s1["live_format_selected"] - s0["live_format_selected"], 2)
        self.assertGreaterEqual(traced_ids.count(sel_bid), 2, traced_ids)
        for bid in bg_l1_bids:
            self.assertEqual(traced_ids.count(bid), 0, f"unselected L1 pane {bid} was format-polled: {traced_ids}")
            self.assertEqual(
                s1["live_format_targets"].get(bid, 0) - s0["live_format_targets"].get(bid, 0),
                0,
                f"unselected L1 pane {bid} live_format_targets changed: {s0['live_format_targets']} -> {s1['live_format_targets']}",
            )
        # Any format call on the L3-only background pane must come strictly from L3 fallback, never live sampling.
        self.assertEqual(
            s1["live_format_targets"].get(bg_l3_bid, 0) - s0["live_format_targets"].get(bg_l3_bid, 0),
            0,
        )
        if traced_ids.count(bg_l3_bid) > 0:
            self.assertGreaterEqual(s1["l3_format_calls"] - s0["l3_format_calls"], traced_ids.count(bg_l3_bid))
        self.assertEqual(s1["live_redraws"] - s0["live_redraws"], 0)

        # Transition to done (single OSC report) and let debounced refresh settle before switching & closing.
        flag.write_text("done")
        self.wait(lambda: any(it["block_id"] == sel_bid and it["state"] == "done"
                              for it in self.agent_call(panel, "snapshot")["items"]))
        other_bid = next(it["block_id"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] != sel_bid)
        self.agent_call(panel, "select", {"block_id": other_bid})
        time.sleep(0.2)
        retained = next(it["steps"] for it in self.agent_call(panel, "snapshot")["items"] if it["block_id"] == sel_bid)
        self.assertTrue(any("steady_step.lua" in st for st in retained), retained)

        # Closing pane prunes its live_steps and live_format_targets entries.
        before_snap = self.agent_call(panel, "snapshot")
        before_cache = before_snap["stats"]["cache_sizes"]["live_steps"]
        self.assertIn(sel_bid, before_snap["stats"]["live_format_targets"])
        self.rex("window", "close", "-s", self.sid, sel_wid, raw=True)
        self.wait(lambda: all(it["block_id"] != sel_bid for it in self.agent_call(panel, "snapshot")["items"]))
        after_snap = self.agent_call(panel, "snapshot")
        after_cache = after_snap["stats"]["cache_sizes"]["live_steps"]
        self.assertLess(after_cache, before_cache)
        self.assertNotIn(sel_bid, after_snap["stats"]["live_format_targets"])

        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_steps_scroll_and_live_input_routing(self):
        rx = self.home / "message_input.bin"
        reply = (
            " ".join(f"SEG{i:02d}_alpha_beta_gamma_delta_word" for i in range(1, 7))
            + " 已修复窄屏截断问题并补充了中文宽度测试 FINAL_CJK_SEG08"
        )
        cli = self.make_fake_cli("claude",
            "import os, sys, tty\n"
            "tty.setraw(0)\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            f"sys.stdout.write('{self.osc7501('working', app='claude-code')}')\n"
            f"print({reply!r}, end='\\r\\n', flush=True)\n"
            f"with open({str(rx)!r}, 'wb', buffering=0) as log:\n"
            "    while data := os.read(0, 4096): log.write(data)\n")
        _, bid = self.open_agent_pane("message-routing", cli)

        # All standalone scopes (tab, session, all) are strictly steps-only with ZERO VT polling.
        for action, target_bid in (("agents", bid), ("agents_session", self.bid), ("agents_all", self.bid)):
            p = self.invoke(action=action, bid=target_bid)["created"]["block_id"]
            self.wait_agents(p, lambda s: any(it["block_id"] == bid and it["source"] == "L1" for it in s["items"]))
            s0 = self.agent_call(p, "snapshot")
            self.assertEqual(s0["message_mode"], "steps", action)
            self.assertFalse(s0["interact"], action)
            self.assertEqual(s0["stats"]["vt_format_calls"], 0, action)
            self.assertEqual(s0["stats"]["cache_sizes"]["vt_cache"], 0, action)
            self.assertFalse(self.agent_call(p, "set_message_mode", {"mode": "live"})["ok"], action)
            self.assertTrue(self.agent_call(p, "set_message_mode", {"mode": "steps"})["ok"], action)
            self.assertFalse(self.agent_call(p, "set_interact", {"enabled": True})["ok"], action)
            self.rex("block", "close", "-s", self.sid, p, raw=True)

        panel = self.invoke(action="agents_session")["created"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 50, "rows": 11})
        self.wait_agents(panel, lambda s: any(it["block_id"] == bid and it["source"] == "L1" for it in s["items"]))
        self.agent_call(panel, "select", {"block_id": bid})

        def press(key):
            self.rex("send-key", "-b", panel, key, raw=True)

        def snapshot():
            return self.agent_call(panel, "snapshot")

        def screen():
            return self.rex("capture", "-b", panel, "--trim", raw=True)

        # Full current-turn reply wraps (including CJK) and scrolls in DEFAULT (unexpanded) mode!
        self.wait(lambda: "FINAL_CJK_SEG08" in screen() and snapshot()["msg_max_scroll"] >= 3)
        self.assertEqual(snapshot()["message_mode"], "steps")
        self.assertFalse(snapshot()["msg_expanded"])
        self.assertNotIn("\ufffd", screen())

        # Clicking Message or pressing i / m / 0 must keep the board read-only and never poll VT.
        y = next(i for i, line in enumerate(screen().splitlines()) if "FINAL_CJK_SEG08" in line)
        for action in ("press", "release"):
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": panel,
                "event": {"type": "mouse", "payload": {"action": action, "button": "left", "x": 5, "y": y}},
            }), raw=True)
        for key in ("i", "m", "0"):
            press(key)
        time.sleep(0.15)
        self.assertFalse(snapshot()["interact"])
        self.assertEqual(snapshot()["message_mode"], "steps")
        self.assertEqual(snapshot()["stats"]["vt_format_calls"], 0)

        for key, offset in (("[", 1), ("]", 0), ("pageup", 3), ("pagedown", 0), ("[", 1)):
            press(key)
            self.wait(lambda: snapshot()["msg_scroll"] == offset)
        press("e")
        self.wait(lambda: snapshot()["msg_expanded"])
        press("Escape")
        self.wait(lambda: not snapshot()["msg_expanded"] and not snapshot()["msg_scrolled"])
        self.assertEqual(snapshot()["message_mode"], "steps")
        self.assertEqual(snapshot()["stats"]["vt_format_calls"], 0)
        self.assertEqual(rx.read_bytes(), b"")
        self.rex("block", "close", "-s", self.sid, panel, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_vt_fidelity_and_adversarial_isolation(self):
        # Styled corpus with RGB, 256, ANSI, bold/dim/italic/undercurl/strike/reverse, CJK, emoji, OSC 8, 58;2, and cursor.
        self.wait_for_diff_plugin()
        corpus_cli = self.make_fake_cli("claude",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=claude-code\\x1b\\\\')\n"
            "lines = [\n"
            "    '\\x1b[1;38;2;255;100;50mTRUECOLOR\\x1b[0m \\x1b[2;3;4:3;9;48;5;236mDICS\\x1b[0m \\x1b[7mREV\\x1b[0m',\n"
            "    '\\x1b[32m+ added\\x1b[0m  \\x1b[31m- removed\\x1b[0m  \\x1b[93mbright\\x1b[0m',\n"
            "    '中文宽度测试ABC🚀END',\n"
            "    '\\x1b]8;;https://example.com\\x1b\\\\HYPERLINK\\x1b]8;;\\x1b\\\\ \\x1b[58;2;255;0;0;4:3mRED_CURL\\x1b[0m',\n"
            "]\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[H' + '\\r\\n'.join(lines) + '\\x1b[3;5H')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "vt_fid")
        adv_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=codex\\x1b\\\\')\n"
            "sys.stdout.write('\\x1b[?1049h\\x1b[2J\\x1b[1;1HATTACK_TOP\\x1b[1;5r\\x1b[6n\\x1b[c')\n"
            "sys.stdout.write('\\x1b]52;c;ZXZpbA==\\x07\\x1b_Ga=T;AAAA\\x1b\\\\')\n"
            "sys.stdout.buffer.write(b'\\xe4\\xb8\\r\\n')\n"
            "sys.stdout.write('ADV_SAFE_MARKER_0123456789中文边界测试\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "vt_adv")

        wid, main = self.focus()
        _, cbid = self.open_agent_pane("vt-fid", corpus_cli)
        _, abid = self.open_agent_pane("vt-adv", adv_cli)
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": cbid, "method": "resize", "args": {"columns": 100, "rows": 30},
        }), raw=True)
        self.rex("focus", main, raw=True)
        self.wait_for_plugin("com.rexue.tasks.view")
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait_agents(strip, lambda s: len(s["items"]) == 2)
        self.agent_call(strip, "select", {"block_id": cbid})
        self.agent_call(strip, "jump", {"block_id": cbid})
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        panel = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 70, "rows": 20})
        self.wait(lambda: "RED_CURL" in self.rex("capture", "-b", panel, "--trim", raw=True))
        snap = self.agent_call(panel, "snapshot")
        self.assertEqual(snap["message_mode"], "live")
        rect = self.agent_call(panel, "image_frame")["msg_rect"]
        self.assertIsNotNone(rect)

        # Verify target PTY size is completely untouched.
        sz = json.loads(self.rex("block", "call", "-s", self.sid, "-b", cbid, "size", raw=True))
        self.assertEqual((sz["columns"], sz["rows"]), (100, 30))

        # Cell-by-cell comparison over the Dev view VT rectangle (TrueColor/256/undercurl->underline preserved).
        src_vt = json.loads(self.rex("block", "call", "-s", self.sid, "-b", cbid, "format", json.dumps({
            "format": "vt",
            "area": {"from": {"tag": "active", "x": 0, "y": 0}, "to": {"tag": "active", "x": rect["w"] - 1, "y": rect["h"] - 1}, "rectangle": True},
            "extra_cursor": True,
        }), raw=True))["content"]
        dst_vt = json.loads(self.rex("block", "call", "-s", self.sid, "-b", panel, "format", json.dumps({
            "format": "vt",
            "area": {"from": {"tag": "active", "x": rect["x1"] - 1, "y": rect["y1"] - 1}, "to": {"tag": "active", "x": rect["x1"] + rect["w"] - 2, "y": rect["y1"] + rect["h"] - 2}, "rectangle": True},
        }), raw=True))["content"]
        self.assertIn("38;2;255;100;50m\x1b[48;2;7;9;15mTRUECOLOR", dst_vt)
        self.assertIn("48;5;236mDICS", dst_vt)
        self.assertIn("\x1b[4m", dst_vt)  # undercurl degraded to underline
        self.assertNotIn("https://example.com", dst_vt)
        self.assertNotIn("58;2;", dst_vt)
        src_plain = re.sub(r"\x1b\[[0-9;:?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", src_vt)
        dst_plain = re.sub(r"\x1b\[[0-9;:?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)", "", dst_vt)
        for line in ("TRUECOLOR", "DICS", "REV", "+ added", "- removed", "中文宽度测试", "HYPERLINK", "RED_CURL"):
            self.assertIn(line, src_plain)
            self.assertIn(line, dst_plain)

        # Adversarial frame must not corrupt Dev view bar or emit U+FFFD.
        self.agent_call(strip, "select", {"block_id": abid})
        self.agent_call(strip, "jump", {"block_id": abid})
        self.wait(lambda: "ADV_SAFE_MARKER" in self.rex("capture", "-b", panel, "--trim", raw=True))
        adv_cap = self.rex("capture", "-b", panel, "--trim", raw=True)
        self.assertIn("◢ Ctrl+] ◤ Agents", adv_cap)
        self.assertNotIn("\ufffd", adv_cap)
        self.assertNotIn("ZXZpbA", adv_cap)
        self.assertNotIn("_Ga=T", adv_cap)
        self.rex("block", "close", "-s", self.sid, strip, raw=True)
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_interact_roundtrip_focus_and_pan(self):
        self.wait_for_diff_plugin()
        rx_log = self.home / "tui_rx.jsonl"
        tui_cli = self.make_fake_cli("pi",
            "import sys, os, tty, termios, select, json, time\n"
            f"log_path = {str(rx_log)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "items = ['Alpha', 'Beta', 'Gamma']\n"
            "sel, mode, buf = 0, 'menu', ''\n"
            "def log(o):\n"
            "    with open(log_path, 'a') as f: f.write(json.dumps(o) + '\\n')\n"
            "def draw():\n"
            "    out = ['\\x1b[2J\\x1b[H']\n"
            "    out.append('TUI_HDR mode=' + mode + ' ' + ('X'*60) + 'RIGHT_EDGE\\r\\n')\n"
            "    for i, it in enumerate(items):\n"
            "        out.append((f'\\x1b[7m> {it}\\x1b[0m\\r\\n') if i == sel else (f'  {it}\\r\\n'))\n"
            "    out.append(f'BUF:{buf}\\r\\n')\n"
            "    if mode == 'confirm': out.append('Allow? [y/n]\\r\\n')\n"
            "    elif mode == 'done': out.append('APPROVED\\r\\n')\n"
            "    elif mode == 'aborted': out.append('ABORTED\\r\\n')\n"
            "    sys.stdout.write(''.join(out)); sys.stdout.flush()\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\\\x1b[?1049h\\x1b[?2004h\\x1b[?1000;1006h')\n"
            "    draw()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 4096)\n"
            "        if not d: break\n"
            "        log({'rx': d.decode('utf-8', errors='replace')})\n"
            "        if d == b'\\x03': mode = 'aborted'; draw()\n"
            "        elif d == b'\\x1b[B': sel = min(2, sel + 1); draw()\n"
            "        elif d.startswith(b'\\x1b[<0;') and d.endswith(b'M'):\n"
            "            cy = int(d[5:-1].decode().split(';')[1])\n"
            "            if 2 <= cy <= 4: sel = cy - 2; draw()\n"
            "        elif d.startswith(b'\\x1b[200~') and d.endswith(b'\\x1b[201~'):\n"
            "            buf += d[6:-6].decode('utf-8', errors='replace').replace('\\n', '|'); draw()\n"
            "        elif d == b'\\r':\n"
            "            if mode == 'menu': mode = 'input'\n"
            "            elif mode == 'input': mode = 'confirm'\n"
            "            draw()\n"
            "        elif mode == 'confirm' and d == b'y': mode = 'done'; draw()\n"
            "        elif mode == 'input': buf += d.decode('utf-8', errors='replace'); draw()\n"
            "finally:\n"
            "    sys.stdout.write('\\x1b[?1000;1006l\\x1b[?2004l\\x1b[?1049l'); sys.stdout.flush()\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n", "vt_tui")

        wid, main = self.focus()
        wid_t, tbid = self.open_agent_pane("vt-tui", tui_cli)
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": tbid, "method": "resize", "args": {"columns": 100, "rows": 30},
        }), raw=True)
        self.rex("focus", main, raw=True)
        self.wait_for_plugin("com.rexue.tasks.view")
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait_agents(strip, lambda s: any(it["block_id"] == tbid for it in s["items"]))
        self.agent_call(strip, "select", {"block_id": tbid})
        self.agent_call(strip, "jump", {"block_id": tbid})
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        panel = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 50, "rows": 20})
        self.wait(lambda: "TUI_HDR" in self.rex("capture", "-b", panel, "--trim", raw=True))
        rect = self.agent_call(panel, "image_frame")["msg_rect"]
        self.assertIsNotNone(rect)

        # Pan right via vt_pan and re-anchor with follow=True.
        self.agent_call(panel, "vt_pan", {"dx": 60})
        self.wait(lambda: not self.agent_call(panel, "snapshot")["vt_follow"])
        self.assertIn("RIGHT_EDGE", self.rex("capture", "-b", panel, "--trim", raw=True))
        self.agent_call(panel, "vt_pan", {"follow": True})
        self.wait(lambda: self.agent_call(panel, "snapshot")["vt_follow"])

        # Click inside Dev view (target row 2 = Beta) forwards SGR M then lowercase m.
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": panel,
            "event": {"type": "mouse", "payload": {"button": "left", "action": "press", "x": rect["x1"] + 3, "y": rect["y1"] + 1}},
        }), raw=True)
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": panel,
            "event": {"type": "mouse", "payload": {"button": "left", "action": "release", "x": rect["x1"] + 3, "y": rect["y1"] + 1}},
        }), raw=True)
        self.wait(lambda: rx_log.exists() and "5;3M" in rx_log.read_text() and "5;3m" in rx_log.read_text())

        # Drive arrows, Enter, bracketed paste, confirm, Ctrl+C, then Ctrl+] returns focus to Dev strip.
        for k in ("down", "enter"):
            self.rex("send-key", "-s", self.sid, "-b", panel, k, raw=True)
            time.sleep(0.05)
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": panel,
            "event": {"type": "paste", "payload": {"text": "hi\n中文"}},
        }), raw=True)
        time.sleep(0.05)
        for k in ("enter", "y", "ctrl+c"):
            self.rex("send-key", "-s", self.sid, "-b", panel, k, raw=True)
            time.sleep(0.05)
        self.wait(lambda: "ABORTED" in self.rex("capture", "-b", panel, "--trim", raw=True))
        self.assertIn("hi|中文", self.rex("capture", "-b", panel, "--trim", raw=True))

        self.rex("send-key", "-s", self.sid, "-b", panel, "ctrl+]", raw=True)
        self.assertEqual(self.focus(), (wid, strip))
        rx_items = [json.loads(ln)["rx"] for ln in rx_log.read_text().splitlines()]
        self.assertIn("\x1b[B", rx_items)
        self.assertIn("\x1b[200~hi\n中文\x1b[201~", rx_items)
        self.assertIn("\x03", rx_items)
        self.assertNotIn("\x1d", rx_items)

        # Closing target while Dev view is active forces interact=false without resizing target or server warnings.
        sz = json.loads(self.rex("block", "call", "-s", self.sid, "-b", tbid, "size", raw=True))
        self.assertEqual((sz["columns"], sz["rows"]), (100, 30))
        self.rex("window", "close", "-s", self.sid, wid_t, raw=True)
        self.wait(lambda: not self.agent_call(panel, "snapshot")["interact"])
        self.rex("block", "close", "-s", self.sid, strip, raw=True)
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_vt_o1_background_and_kitty_interact(self):
        self.wait_for_diff_plugin()
        self.install_test_bees()
        bg_cli = self.make_fake_cli("pi",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\')\n"
            "sys.stdout.write('BG_ONLY_LINE\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "vt_bg")
        echo_cli = self.make_fake_cli("codex",
            "import sys, os, tty, termios, select, time\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    buf = ''\n"
            "    sys.stdout.write('\\x1b]7501;state=working:app=codex\\x1b\\\\\\x1b[?1049h\\x1b[2J\\x1b[HECHO_READY\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 1024)\n"
            "        if not d: break\n"
            "        if d == b'\\x03': sys.stdout.write('GOT_CTRL_C\\r\\n')\n"
            "        else:\n"
            "            buf += d.decode('utf-8', errors='replace')\n"
            "            sys.stdout.write('\\x1b[2;1HRX:' + buf + '\\r\\n')\n"
            "        sys.stdout.flush()\n"
            "finally:\n"
            "    sys.stdout.write('\\x1b[?1049l'); sys.stdout.flush()\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n", "vt_kitty_echo")

        wid, main = self.focus()
        _, bg_bid = self.open_agent_pane("vt-bg", bg_cli)
        _, echo_bid = self.open_agent_pane("vt-echo", echo_cli)

        # 1. Standalone Kitty Agents (Session) is strictly steps-only (0 VT polls, i/m ignored, e expands).
        panel = self.invoke(action="agents_session", bid=echo_bid)["created"]
        host = panel["block_id"]
        self.wait(lambda: len(self.agents_controllers()) == 1)
        controller, = self.agents_controllers()
        self.wait_agents(controller, lambda s: len(s["items"]) == 2)
        self.agent_call(controller, "select", {"block_id": echo_bid})
        for key in ("i", "m"):
            self.rex("send-key", "-s", self.sid, "-b", host, key, raw=True)
        time.sleep(0.5)
        ksnap = self.agent_call(controller, "snapshot")
        self.assertEqual(ksnap["message_mode"], "steps")
        self.assertFalse(ksnap["interact"])
        self.assertEqual(ksnap["stats"]["vt_format_calls"], 0)
        self.assertEqual(ksnap["stats"]["live_format_other"], 0)
        self.rex("send-key", "-s", self.sid, "-b", host, "e", raw=True)
        self.wait(lambda: self.agent_call(controller, "snapshot")["msg_expanded"])
        self.rex("send-key", "-s", self.sid, "-b", host, "q", raw=True)
        self.wait(lambda: not self.agents_controllers())

        # 2. Rexue Studio retains live VT + O(1) background isolation + interactive input forwarding.
        self.wait_for_plugin("com.rexue.tasks.view")
        self.rex("focus", main, raw=True)
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait(lambda: len(self.agents_controllers()) == 1)
        sctrl, = self.agents_controllers()
        self.wait_agents(sctrl, lambda s: len(s["items"]) == 2)
        self.agent_call(sctrl, "select", {"block_id": echo_bid})
        self.rex("send-key", "-s", self.sid, "-b", strip, "enter", raw=True)
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        dev_view = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(dev_view, "resize", {"columns": 64, "rows": 20})
        self.wait(lambda: "ECHO_READY" in self.rex("capture", "-s", self.sid, "-b", dev_view, "--trim", raw=True))
        s0 = self.agent_call(dev_view, "snapshot")["stats"]
        time.sleep(1.0)
        s1 = self.agent_call(dev_view, "snapshot")["stats"]
        self.assertEqual(s1["live_format_other"], 0)
        self.assertEqual(s1["live_format_targets"].get(bg_bid, 0) - s0["live_format_targets"].get(bg_bid, 0), 0)
        self.assertEqual(s1["vt_redraws"] - s0["vt_redraws"], 0)
        self.rex("send", "-s", self.sid, "-b", dev_view, "hello", raw=True)
        self.wait(lambda: "RX:hello" in self.rex("capture", "-s", self.sid, "-b", dev_view, "--trim", raw=True))
        self.rex("send-key", "-s", self.sid, "-b", dev_view, "ctrl+c", raw=True)
        self.wait(lambda: "GOT_CTRL_C" in self.rex("capture", "-s", self.sid, "-b", dev_view, "--trim", raw=True))
        self.rex("send-key", "-s", self.sid, "-b", dev_view, "ctrl+]", raw=True)
        self.rex("send-key", "-s", self.sid, "-b", strip, "q", raw=True)
        self.wait(lambda: not self.agents_controllers())
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_interact_identity_and_scope_guards(self):
        self.wait_for_diff_plugin()
        # 1. Standalone board rejects interact/write/paste outright (steps-only).
        # 2. Rexue Studio dev_owner forwards to normal child subprocess, and blocks forwarding on execv() into non-agent.
        child_log = self.home / "pi_child.log"
        recv_log = self.home / "non_agent_recv.log"
        exec_flag = self.home / "do_exec"
        recv_py = self.home / "receiver.py"
        recv_py.write_text(
            "import sys, os, tty, termios, select, time\n"
            f"out = {str(recv_log)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b[2J\\x1b[HRECEIVER_READY\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 1024)\n"
            "        if not d: break\n"
            "        with open(out, 'ab') as f: f.write(d)\n"
            "finally:\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n"
        )
        child_py = self.home / "agent_child.py"
        child_py.write_text(
            "import sys, os, tty, termios, select, time\n"
            f"out, flag = {str(child_log)!r}, {str(exec_flag)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b[2J\\x1b[HCHILD_READY\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    while not os.path.exists(flag):\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 1024)\n"
            "        if not d: break\n"
            "        with open(out, 'ab') as f: f.write(d)\n"
            "finally:\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n"
        )
        pi_cli = self.make_fake_cli("pi",
            "import os, sys, subprocess\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\')\n"
            "sys.stdout.flush()\n"
            f"subprocess.call([sys.executable, {str(child_py)!r}])\n"
            f"os.execv(sys.executable, [sys.executable, {str(recv_py)!r}])\n", "pi_exec_guard")

        wid, main = self.focus()
        wid_pi, pi_bid = self.open_agent_pane("pi-guard", pi_cli)

        # Standalone board must reject interact/write/paste outright.
        board = self.invoke(action="agents_session")["created"]["block_id"]
        self.wait_agents(board, lambda s: any(it["block_id"] == pi_bid for it in s["items"]))
        self.agent_call(board, "select", {"block_id": pi_bid})
        self.assertFalse(self.agent_call(board, "set_interact", {"enabled": True})["ok"])
        self.assertFalse(self.agent_call(board, "interact_write", {"data": "nope"})["ok"])
        self.assertFalse(self.agent_call(board, "interact_paste", {"text": "nope"})["ok"])
        self.rex("block", "close", "-s", self.sid, board, raw=True)

        # Rexue Studio dev_owner forwards to normal child subprocess and blocks immediately on execv() into non-agent.
        self.wait_for_plugin("com.rexue.tasks.view")
        self.rex("focus", main, raw=True)
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait_agents(strip, lambda s: any(it["block_id"] == pi_bid for it in s["items"]))
        self.agent_call(strip, "select", {"block_id": pi_bid})
        self.agent_call(strip, "jump", {"block_id": pi_bid})
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        panel = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 60, "rows": 20})
        self.wait(lambda: "CHILD_READY" in self.rex("capture", "-b", panel, "--trim", raw=True))

        self.rex("send", "-s", self.sid, "-b", panel, "ok", raw=True)
        self.wait(lambda: child_log.exists() and b"ok" in child_log.read_bytes())

        exec_flag.write_text("go")
        self.wait(lambda: "RECEIVER_READY" in self.rex("capture", "-s", self.sid, "-b", pi_bid, "--trim", raw=True))
        self.rex("send-key", "-s", self.sid, "-b", panel, "y", raw=True)
        time.sleep(0.2)
        self.assertFalse(self.agent_call(panel, "snapshot")["interact"])
        self.assertEqual(recv_log.read_bytes() if recv_log.exists() else b"", b"")
        self.assertIn("Agent exited", self.rex("capture", "-b", panel, "--trim", raw=True))
        self.rex("window", "close", "-s", self.sid, wid_pi, raw=True)
        self.rex("block", "close", "-s", self.sid, strip, raw=True)
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_mouse_gesture_action_and_wheel(self):
        self.wait_for_diff_plugin()
        rx_log = self.home / "mouse_rx.jsonl"
        mouse_cli = self.make_fake_cli("pi",
            "import sys, os, tty, termios, select, json\n"
            f"out = {str(rx_log)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\\\x1b[?1049h\\x1b[?1000;1002;1006h\\x1b[2J\\x1b[H')\n"
            "    for i in range(1, 25): sys.stdout.write(f'ROW_{i:02d}\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 4096)\n"
            "        if not d: break\n"
            "        with open(out, 'a') as f: f.write(json.dumps(d.decode('utf-8', errors='replace')) + '\\n')\n"
            "finally:\n"
            "    sys.stdout.write('\\x1b[?1006l\\x1b[?1002l\\x1b[?1000l\\x1b[?1049l'); sys.stdout.flush()\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n", "mouse_rev69")
        plain_cli = self.make_fake_cli("codex",
            "import sys, time\n"
            "sys.stdout.write('\\x1b]7501;state=working:app=codex\\x1b\\\\\\x1b[?1049h\\x1b[2J\\x1b[H')\n"
            "for i in range(1, 30): sys.stdout.write(f'PLAIN_{i:02d}\\r\\n')\n"
            "sys.stdout.flush()\n"
            "time.sleep(60)\n", "mouse_plain")

        wid, main = self.focus()
        _, mbid = self.open_agent_pane("mouse-on", mouse_cli)
        _, pbid = self.open_agent_pane("mouse-off", plain_cli)
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": mbid, "method": "resize", "args": {"columns": 80, "rows": 26},
        }), raw=True)
        self.rex("focus", main, raw=True)
        self.wait_for_plugin("com.rexue.tasks.view")
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait_agents(strip, lambda s: len(s["items"]) == 2)
        self.agent_call(strip, "select", {"block_id": mbid})
        self.agent_call(strip, "jump", {"block_id": mbid})
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        panel = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 60, "rows": 20})
        self.wait(lambda: "ROW_24" in self.rex("capture", "-b", panel, "--trim", raw=True))
        rect = self.agent_call(panel, "image_frame")["msg_rect"]
        sy = self.agent_call(panel, "snapshot")["vt_pan_y"]
        cx, cy = rect["x1"] + 2, rect["y1"] + 1  # 0-based event coords
        expected_tx = (cx - (rect["x1"] - 1)) + 1
        expected_ty = (cy - (rect["y1"] - 1)) + sy + 1

        # Click gesture delivers uppercase M then lowercase m.
        for action in ("press", "release"):
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": panel,
                "event": {"type": "mouse", "payload": {"action": action, "button": "left", "x": cx, "y": cy}},
            }), raw=True)
        self.wait(lambda: rx_log.exists() and len(rx_log.read_text().splitlines()) >= 2)
        got = [json.loads(ln) for ln in rx_log.read_text().splitlines()]
        self.assertEqual(got[:2], [
            f"\x1b[<0;{expected_tx};{expected_ty}M",
            f"\x1b[<0;{expected_tx};{expected_ty}m",
        ], got)

        # Wheel uses delta_y (SGR 64 up / 65 down).
        for dy in (-3, 3):
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": panel,
                "event": {"type": "wheel", "payload": {"x": cx, "y": cy, "delta_y": dy, "delta_x": 0}},
            }), raw=True)
        self.wait(lambda: len(rx_log.read_text().splitlines()) >= 4)
        got = [json.loads(ln) for ln in rx_log.read_text().splitlines()]
        self.assertIn(f"\x1b[<64;{expected_tx};{expected_ty}M", got)
        self.assertIn(f"\x1b[<65;{expected_tx};{expected_ty}M", got)

        # Target without mouse reporting scrolls local Dev view viewport instead.
        self.agent_call(strip, "select", {"block_id": pbid})
        self.agent_call(strip, "jump", {"block_id": pbid})
        self.wait(lambda: "PLAIN_" in self.rex("capture", "-b", panel, "--trim", raw=True))
        rect2 = self.agent_call(panel, "image_frame")["msg_rect"]
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": panel,
            "event": {"type": "wheel", "payload": {"x": rect2["x1"] + 1, "y": rect2["y1"] + 1, "delta_y": -3, "delta_x": 0}},
        }), raw=True)
        self.wait(lambda: not self.agent_call(panel, "snapshot")["vt_follow"])
        self.rex("block", "close", "-s", self.sid, strip, raw=True)
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_kitty_host_bracketed_paste_and_mouse(self):
        self.install_test_bees()
        rx_log = self.home / "kitty_host_rx.jsonl"
        target_cli = self.make_fake_cli("pi",
            "import sys, os, tty, termios, select, json\n"
            f"out = {str(rx_log)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\\\x1b[?1049h\\x1b[?2004h\\x1b[2J\\x1b[H')\n"
            "    sys.stdout.write('Kitty host reply line for steps mode.\\r\\n')\n"
            "    sys.stdout.flush()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 4096)\n"
            "        if not d: break\n"
            "        with open(out, 'a') as f: f.write(json.dumps(d.decode('utf-8', errors='replace')) + '\\n')\n"
            "finally:\n"
            "    sys.stdout.write('\\x1b[?2004l\\x1b[?1049l'); sys.stdout.flush()\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n", "kitty_host_pm")

        _, tbid = self.open_agent_pane("k-pm", target_cli)
        panel = self.invoke(action="agents_session", bid=tbid)["created"]
        host = panel["block_id"]
        self.wait(lambda: len(self.agents_controllers()) == 1)
        ctrl, = self.agents_controllers()
        self.wait_agents(ctrl, lambda s: any(it["block_id"] == tbid for it in s["items"]))
        self.agent_call(ctrl, "select", {"block_id": tbid})
        self.wait(lambda: "Kitty host reply line" in self.rex("capture", "-s", self.sid, "-b", host, "--trim", raw=True))

        # Kitty host enables mouse (1000/1002/1006) and bracketed paste (2004) while running steps-only.
        modes = json.loads(self.rex("block", "call", "-s", self.sid, "-b", host, "modes", raw=True))["modes"]
        on_nums = {m["number"] for m in modes if m.get("set")}
        for num in (1000, 1002, 1006, 2004):
            self.assertIn(num, on_nums, on_nums)
        self.assertEqual(self.agent_call(ctrl, "snapshot")["message_mode"], "steps")
        self.assertEqual(self.agent_call(ctrl, "snapshot")["stats"]["vt_format_calls"], 0)

        # Board-mode paste must be drained & discarded (never quits host, never leaks to target).
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": host,
            "event": {"type": "paste", "payload": {"text": "qix\n"}},
        }), raw=True)
        time.sleep(0.2)
        self.assertEqual(len(self.agents_controllers()), 1)
        self.assertFalse(self.agent_call(ctrl, "snapshot")["interact"])
        self.assertEqual(rx_log.read_text() if rx_log.exists() else "", "")

        # Oversized (>256 KiB) paste in Board mode MUST drain until ESC[201~ and discard completely.
        oversized_lua = (
            f'local r, e = rex.call("block.method", {{ session_id = {json.dumps(self.sid)}, '
            f'block_id = {json.dumps(host)}, method = "input", '
            'args = { parts = { { paste = string.rep("a", 262144) .. "q\\nTAIL" } } } }); '
            'assert(r and r.bytes_written and r.bytes_written > 262144, tostring(e)); return r'
        )
        res_b = self.rex("do", "-s", self.sid, "-e", oversized_lua)
        self.assertGreater(res_b["bytes_written"], 262144, res_b)
        self.wait(lambda: "Paste too large" in self.rex("capture", "-s", self.sid, "-b", host, "--trim", raw=True), timeout=15)
        self.assertFalse(self.agent_call(ctrl, "snapshot")["interact"])
        self.assertEqual(rx_log.read_text() if rx_log.exists() else "", "")

        # Clicking inside Message on Kitty host keeps steps-only mode and leaks 0 bytes to target.
        for action in ("press", "release"):
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": host,
                "event": {"type": "mouse", "payload": {"action": action, "button": "left", "x": 5, "y": 12}},
            }), raw=True)
        time.sleep(0.15)
        self.assertFalse(self.agent_call(ctrl, "snapshot")["interact"])
        self.assertEqual(self.agent_call(ctrl, "snapshot")["stats"]["vt_format_calls"], 0)
        self.assertEqual(rx_log.read_text() if rx_log.exists() else "", "")
        self.rex("send-key", "-s", self.sid, "-b", host, "q", raw=True)
        self.wait(lambda: not self.agents_controllers())
        self.assertEqual(self.server_warn_errors(), [])

    def test_agents_live_vt_size_refresh_without_event_and_cjk_left_crop(self):
        self.wait_for_diff_plugin()
        rx_log = self.home / "cjk_crop_rx.jsonl"
        cjk_cli = self.make_fake_cli("pi",
            "import sys, os, tty, termios, select, json\n"
            f"out = {str(rx_log)!r}\n"
            "fd = sys.stdin.fileno()\n"
            "old = termios.tcgetattr(fd)\n"
            "try:\n"
            "    tty.setraw(fd)\n"
            "    sys.stdout.write('\\x1b]7501;state=working:app=pi\\x1b\\\\\\x1b[?1049h\\x1b[?1000;1006h\\x1b[2J\\x1b[H')\n"
            "    sys.stdout.write('AAAAAAA测试0123456789\\r\\nBBBBBBBB123456789\\x1b[1;1H')\n"
            "    sys.stdout.flush()\n"
            "    while True:\n"
            "        r, _, _ = select.select([fd], [], [], 0.05)\n"
            "        if not r: continue\n"
            "        d = os.read(fd, 4096)\n"
            "        if not d: break\n"
            "        with open(out, 'a') as f: f.write(json.dumps(d.decode('utf-8', errors='replace')) + '\\n')\n"
            "finally:\n"
            "    sys.stdout.write('\\x1b[?1006l\\x1b[?1000l\\x1b[?1049l'); sys.stdout.flush()\n"
            "    termios.tcsetattr(fd, termios.TCSADRAIN, old)\n", "cjk_crop_cli")

        wid, main = self.focus()
        _, tbid = self.open_agent_pane("cjk-crop", cjk_cli)
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": tbid, "method": "resize", "args": {"columns": 80, "rows": 24},
        }), raw=True)
        self.rex("focus", main, raw=True)
        self.wait_for_plugin("com.rexue.tasks.view")
        strip, diff, tasks = self.invoke(action="studio")["created"]["block_ids"]
        self.wait_agents(strip, lambda s: any(it["block_id"] == tbid for it in s["items"]))
        self.agent_call(strip, "select", {"block_id": tbid})
        self.agent_call(strip, "jump", {"block_id": tbid})
        self.wait(lambda: len(self.agents_layers(wid)) == 2)
        panel = self.agents_layers(wid)[1]["layout"]["block_id"]
        self.agent_call(panel, "resize", {"columns": 60, "rows": 24})
        self.wait(lambda: "BBBBBBBB" in self.rex("capture", "-b", panel, "--trim", raw=True))
        rect = self.agent_call(panel, "image_frame")["msg_rect"]
        self.assertIsNotNone(rect)

        # terminal.size_changed is dropped by before_server_start wrapper.
        # Resize target 80x24 -> 120x40; after >1s polling, vt_pan clamps to real (120-w, 40-h), NOT (80-w, 24-h).
        self.rex("api", "call", "block.method", json.dumps({
            "session_id": self.sid, "block_id": tbid, "method": "resize", "args": {"columns": 120, "rows": 40},
        }), raw=True)
        time.sleep(1.4)
        panned = self.agent_call(panel, "vt_pan", {"dx": 999, "dy": 999})
        self.assertEqual((panned["vt_pan_x"], panned["vt_pan_y"]), (120 - rect["w"], 40 - rect["h"]), panned)

        # Pan to exact sx=8, sy=0 so '测' (cols 7..8) straddles the left crop edge.
        self.agent_call(panel, "vt_pan", {"follow": True})
        self.agent_call(panel, "vt_pan", {"dx": 8, "dy": 0})
        self.wait(lambda: self.agent_call(panel, "snapshot")["vt_pan_x"] == 8)
        cap_lines = self.rex("capture", "-b", panel, "--trim", raw=True).splitlines()
        row0 = cap_lines[rect["y1"] - 1]
        row1 = cap_lines[rect["y1"]]
        self.assertTrue(row0.startswith(" 试0123456789"), f"row0 shifted: {row0!r}")
        self.assertTrue(row1.startswith("123456789"), f"row1 mismatch: {row1!r}")

        # Click visible '0' (viewport col 3, row 0) -> target MUST receive SGR col 12 (NOT 13).
        click_x = (rect["x1"] - 1) + 3
        click_y = rect["y1"] - 1
        for action in ("press", "release"):
            self.rex("api", "call", "block.event", json.dumps({
                "session_id": self.sid, "block_id": panel,
                "event": {"type": "mouse", "payload": {"action": action, "button": "left", "x": click_x, "y": click_y}},
            }), raw=True)
        self.wait(lambda: rx_log.exists() and len(rx_log.read_text().splitlines()) >= 2)
        got = [json.loads(ln) for ln in rx_log.read_text().splitlines()]
        self.assertEqual(got[:2], ["\x1b[<0;12;1M", "\x1b[<0;12;1m"], got)
        self.rex("block", "close", "-s", self.sid, strip, raw=True)
        self.rex("block", "close", "-s", self.sid, diff, raw=True)
        self.rex("block", "close", "-s", self.sid, tasks, raw=True)
        self.assertEqual(self.server_warn_errors(), [])


class RexueNotes(RexueBase):
    # Exercise the installed action itself, with no simulated picker or client.
    config = "init.lua"

    def setUp(self):
        super().setUp()
        self.wait_for_plugin("com.rexue.notes.view")
        self.notes = self.home / ".rex/notes"
        self.original = self.focus()
        self.pane = self.open_notes()["block_ids"][0]
        self.resize(96)

    def open_notes(self, origin="cli", sid=None, bid=None):
        return self.rex("do", "rexue_notes", "--origin", origin, "-s", sid or self.sid,
                        "-b", bid or self.bid)

    def info(self):
        return json.loads(self.rex("block", "call", "-b", self.pane, "info", raw=True))

    def resize(self, cols, rows=24):
        self.rex("block", "call", "-b", self.pane, "resize",
                 json.dumps({"columns": cols, "rows": rows}), raw=True)

    def screen(self):
        return self.rex("capture", "-b", self.pane, "--trim", raw=True)

    def keys(self, *args):
        self.rex("send-key", "-b", self.pane, *args, raw=True)

    def enter_text(self, text):
        self.rex("send", "-b", self.pane, "--", text, raw=True)

    def _cell_width(self, text):
        import unicodedata
        total = 0
        for ch in text:
            if unicodedata.combining(ch):
                continue
            total += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        return total

    def click_at(self, x, y):
        # block.event uses zero-based cells.
        event = {"type": "mouse", "payload": {"button": "left", "kind": "press", "x": x, "y": y}}
        self.rex("api", "call", "-s", self.sid, "block.event",
                 json.dumps({"block_id": self.pane, "event": event}), raw=True)

    def click_text(self, label, row=None):
        lines = self.screen().splitlines()
        candidates = [row] if row is not None else range(len(lines))
        for y in candidates:
            if 0 <= y < len(lines):
                idx = lines[y].find(label)
                if idx != -1:
                    x = self._cell_width(lines[y][:idx])
                    self.click_at(x, y)
                    return (x, y)
        raise AssertionError(f"Could not find {label!r} in row={row}: {lines!r}")

    def click_header(self, label):
        return self.click_text(label, row=0)

    def click_list_action(self, label):
        # The footer repeats both actions as keyboard hints.
        body = self.screen().splitlines()[1:-1]
        rows = [y for y, line in enumerate(body, 1) if " Edit " in line and " Del" in line]
        self.assertEqual(len(rows), 1, body)
        self.click_text(label, row=rows[0])

    def saved(self, text):
        def match():
            return next((p for p in self.notes.glob("*.md") if p.read_text() == text), None)
        self.wait(match)
        return match()

    def assert_notes_float(self, layers, pane):
        self.assertEqual([layer["kind"] for layer in layers], ["tiled", "floating"])
        self.assertEqual(layers[1].get("state", "normal"), "normal")
        self.assertEqual(layers[1]["bounds"], [0.15, 0.15, 0.70, 0.70])
        self.assertEqual([(b["block_id"], b["flavor"]) for b in layers[1]["blocks"]],
                         [(pane, "com.rexue.notes.view")])

    def test_entry_focus_and_reuse(self):
        self.assertEqual(self.focus(), (self.original[0], self.pane))
        window, = self.snapshot()["windows"]
        layers = window["layers"]
        self.assert_notes_float(layers, self.pane)
        self.assertEqual(layers[0]["layout"]["block_id"], self.bid)
        self.assertEqual(self.info()["mode"], "list")
        self.assertEqual(self.info()["count"], 0)
        self.assertFalse(list(self.notes.glob("*.md")))
        self.keys("n")
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("a", "b", "left")
        self.rex("api", "call", "-s", self.sid, "session.set_layer_state",
                 json.dumps({"layer_id": layers[1]["layer_id"], "state": "minimized"}), raw=True)
        self.assertEqual(self.focus(), self.original)
        self.assertEqual(self.snapshot()["windows"][0]["layers"][1]["state"], "minimized")
        again = self.open_notes("palette")
        self.assertTrue(again["reused"])
        self.assertEqual(again["block_ids"], [self.pane])
        self.assertEqual(self.focus(), (self.original[0], self.pane))
        reused, = self.snapshot()["windows"]
        self.assert_notes_float(reused["layers"], self.pane)
        self.assertEqual(reused["layers"][1]["layer_id"], layers[1]["layer_id"])
        bounds = [0.1, 0.2, 0.8, 0.5]
        self.rex("api", "call", "-s", self.sid, "session.resize_layer",
                 json.dumps({"layer_id": layers[1]["layer_id"], "bounds": bounds}), raw=True)
        self.assertEqual(self.open_notes()["block_ids"], [self.pane])
        self.assertEqual(self.snapshot()["windows"][0]["layers"][1]["bounds"], bounds)
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("x", "escape")
        self.assertEqual(self.info()["mode"], "preview")
        # The press closes the pane, so sending a release can race its removal.
        self.rex("block", "send-key", "-s", self.sid, "-b", self.pane, "--action", "press", "q", raw=True)
        self.wait(lambda: self.focus() == self.original)
        self.saved("axb")
        restored, = self.snapshot()["windows"]
        tiled, = restored["layers"]
        self.assertEqual(tiled["layout"], layers[0]["layout"])

    def test_reuse_floats_existing_tiled_editor(self):
        self.keys("n", "a", "b", "ctrl+s", "left")
        note = self.saved("ab")
        self.rex("move", self.pane, "right", self.bid, "-s", self.sid, raw=True)
        tiled, = self.snapshot()["windows"][0]["layers"]
        self.assertEqual({b["block_id"] for b in tiled["blocks"]}, {self.bid, self.pane})
        self.rex("focus", self.bid, raw=True)
        again = self.open_notes()
        self.assertTrue(again["reused"])
        self.assertEqual(again["block_ids"], [self.pane])
        self.assertEqual(self.focus(), (self.original[0], self.pane))
        window, = self.snapshot()["windows"]
        self.assert_notes_float(window["layers"], self.pane)
        self.assertEqual(window["layers"][0]["layout"]["block_id"], self.bid)
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("x", "escape")
        self.wait(lambda: note.read_text() == "axb")

    def test_notes_float_targets_invoking_window_and_preserves_splits(self):
        tab = self.rex("window", "new", "other", "-s", self.sid, "-c", self.main)
        wid = tab["window_id"]
        caller = self.rex("split", "-s", self.sid, "-b", tab["block_ids"][0])["block_ids"][0]
        # Another tab already has Notes open and focused when the caller invokes it.
        self.rex("focus", self.pane, raw=True)
        self.assertEqual(self.focus(), (self.original[0], self.pane))
        before = {w["window_id"]: w["layers"] for w in self.snapshot()["windows"]}
        pane, = self.open_notes("palette", bid=caller)["block_ids"]
        self.assertNotEqual(pane, self.pane)
        self.assertEqual(self.focus(), (wid, pane))
        after = {w["window_id"]: w["layers"] for w in self.snapshot()["windows"]}
        self.assertEqual(after.keys(), before.keys())
        self.assert_notes_float(after[wid], pane)
        self.assertEqual(after[wid][0]["layout"], before[wid][0]["layout"])
        self.assertEqual(after[self.original[0]], before[self.original[0]])

    def test_markdown_round_trip_and_resize(self):
        text = ("# 灵感 Ideas\n\n- **One** and *two*\n- `token`\n> 引用\n"
                "[Guide](https://example.org)\n```lua\nprint('中文')\n```\n")
        self.keys("n")
        # --submit delivers one paste plus Enter. `send` alone floods Rex's key queue.
        self.rex("send", "-b", self.pane, "--submit", text[:-1], raw=True)
        self.keys("escape")
        original = self.saved(text)
        self.assertEqual(self.info()["mode"], "preview")
        self.wait(lambda: "print('中文')" in self.screen())
        preview = self.screen()
        for visible in ("灵感 Ideas", "One", "two", "token", "引用", "Guide"):
            self.assertIn(visible, preview)
        for marker in ("**One**", "`token`", "```lua", "[Guide]("):
            self.assertNotIn(marker, preview)
        self.assertTrue(self.info()["wide"])
        self.resize(36)
        self.wait(lambda: not self.info()["wide"])
        self.assertIn("灵感", self.screen())
        self.keys("enter")
        self.assertIn("**One**", self.screen())
        self.keys("x", "escape")
        self.wait(lambda: original.read_text() == text + "x")
        self.assertEqual(list(self.notes.glob("*.md")), [original])

    def test_autosave_close_and_shared_collection(self):
        self.keys("n")
        self.enter_text("Same title\n第一条")
        first = self.saved("Same title\n第一条")
        # Close from outside the editor, exercising the last unsaved keystroke.
        self.keys("x")
        self.rex("block", "close", self.pane, raw=True)
        self.wait(lambda: first.read_text() == "Same title\n第一条x")
        other = self.rex("new", "unrelated", "-c", self.home)
        sid = other["session_id"]
        self.pane = self.open_notes("palette", sid, self.focus(sid)[1])["block_ids"][0]
        self.resize(96)
        self.assertEqual(self.info()["mode"], "list")
        self.assertEqual(self.info()["count"], 1)
        self.keys("n")
        self.enter_text("Same title\n第二条")
        self.keys("escape")
        second = self.saved("Same title\n第二条")
        self.assertNotEqual(first, second)
        self.keys("d")
        self.assertTrue(self.info()["confirm_delete"])
        self.keys("escape")
        self.assertTrue(second.exists())
        self.keys("d", "y")
        self.wait(lambda: not second.exists())
        self.assertEqual(self.info()["mode"], "list")
        self.assertEqual(first.read_text(), "Same title\n第一条x")

    def test_long_paste_and_control_characters(self):
        text = "# 灵感\n\n" + "中英文混排 · **release** and `code`\n" * 200 + "最后一行"
        self.keys("n")
        self.rex("send", "-b", self.pane, "--submit", text, raw=True)
        self.keys("escape")
        note = self.saved(text + "\n")
        self.keys("end")
        self.wait(lambda: "最后一行" in self.screen())
        self.keys("enter", "left", "left", "backspace", "ctrl+s")
        edited = text[:-2] + text[-1] + "\n"
        self.wait(lambda: note.read_text() == edited)
        self.rex("send", "-b", self.pane, "--submit", "\x1b[31minvisible\x07", raw=True)
        self.wait(lambda: "control characters" in (self.info().get("notice") or ""))
        self.keys("escape")
        self.wait(lambda: not self.info()["dirty"])
        # Rex sends the final Enter separately from the rejected paste.
        self.assertEqual(note.read_text(), edited[:-2] + "\n" + edited[-2:])

    def test_deleted_while_editing_keeps_keyboard_in_editor(self):
        self.keys("n")
        self.enter_text("Keep me")
        self.keys("ctrl+n")
        self.enter_text("Remove me")
        self.keys("ctrl+s")
        other = self.rex("new", "second", "-c", self.home)
        sid = other["session_id"]
        pane = self.open_notes("palette", sid, self.focus(sid)[1])["block_ids"][0]
        # Second pane opens directly in list mode.
        self.rex("send-key", "-s", sid, "-b", pane, "d", "y", raw=True)
        self.wait(lambda: len(list(self.notes.glob("*.md"))) == 1)
        self.open_notes("palette")
        self.assertEqual(self.info()["mode"], "edit")
        self.assertIsNone(self.info().get("selected_id"))
        self.enter_text("dynamic")
        self.keys("ctrl+s")
        self.saved("dynamic")
        self.saved("Keep me")

    def test_forced_close_during_conflict_recovers_copy(self):
        self.keys("n")
        self.enter_text("Draft")
        self.keys("ctrl+s")
        original = self.saved("Draft")
        original.write_text("Another edit")
        self.keys("x", "ctrl+s")
        self.wait(lambda: self.info().get("error"))
        self.rex("block", "close", self.pane, raw=True)
        self.saved("Draftx")
        self.assertEqual(original.read_text(), "Another edit")
        self.assertEqual(len(list(self.notes.glob("*.md"))), 2)

    def test_save_conflict_preserves_both_versions(self):
        self.keys("n")
        self.enter_text("Original")
        self.keys("ctrl+s")
        original = self.saved("Original")
        original.write_text("Updated in another pane")
        self.keys("x", "ctrl+s")
        self.wait(lambda: self.info().get("error"))
        self.assertTrue(self.info()["dirty"])
        self.rex("do", "rexue_notes", "-s", self.sid, "-b", self.bid, failure="Could not refresh Notes")
        self.assertTrue(self.info()["dirty"])
        self.assertEqual(original.read_text(), "Updated in another pane")
        self.keys("ctrl+g")
        self.saved("Originalx")
        self.assertFalse(self.info()["dirty"])
        self.assertEqual(original.read_text(), "Updated in another pane")

    def test_refresh_invalidates_only_obsolete_edit_history(self):
        self.keys("n")
        self.enter_text("Base")
        self.keys("enter", "a", "ctrl+s")
        note = self.saved("Base\na")
        self.open_notes("palette")
        self.keys("ctrl+z", "ctrl+s")
        self.wait(lambda: note.read_text() == "Base\n")
        # There are now snapshots on both the undo and redo stacks.
        note.write_text("Saved elsewhere")
        self.open_notes("palette")
        for key in ("ctrl+y", "ctrl+z"):
            self.keys(key, "ctrl+s")
            self.assertFalse(self.info()["dirty"])
            self.assertEqual(note.read_text(), "Saved elsewhere")

    def test_mouse_search_and_new_protect_drafts(self):
        self.keys("n")
        self.enter_text("Existing")
        self.keys("ctrl+n")
        self.enter_text("Pending")
        # Wide edit header right button ("Preview") saves and opens Page 2; left button ("← Notes") returns to Page 1.
        self.click_header(" Preview")
        self.assertEqual(self.info()["mode"], "preview")
        self.click_header("←")
        self.assertEqual(self.info()["mode"], "list")
        self.click_header("/")
        self.assertTrue(self.info()["filter_mode"])
        self.enter_text("existing")
        self.click_header("+")
        state = self.info()
        self.assertEqual(state["mode"], "edit")
        self.assertFalse(state["filter_mode"])
        self.assertEqual(state["filter_query"], "")
        self.enter_text("Fresh")
        self.keys("ctrl+s")
        self.saved("Fresh")
        self.assertEqual({p.read_text() for p in self.notes.glob("*.md")}, {"Fresh", "Existing", "Pending"})

    def test_search_cannot_replace_a_conflicting_draft(self):
        self.keys("n")
        self.enter_text("Unrelated")
        self.keys("ctrl+n")
        self.enter_text("- [ ] Task")
        self.keys("escape")
        note = self.saved("- [ ] Task")
        note.write_text("Other window")
        self.keys("x")
        self.wait(lambda: self.info().get("error"))
        self.keys("/")
        self.assertFalse(self.info()["filter_mode"])
        self.keys("escape")
        self.assertEqual(self.info()["mode"], "preview")
        self.click_header("←")
        self.assertEqual(self.info()["mode"], "preview")
        self.assertFalse(self.info()["filter_mode"])
        self.assertTrue(self.info()["dirty"])
        self.keys("ctrl+g")
        self.saved("- [x] Task")
        self.assertEqual(note.read_text(), "Other window")

    def test_filtered_delete_never_targets_a_hidden_note(self):
        self.keys("n")
        for title in ("Match old", "Hidden", "Match new"):
            self.enter_text(title)
            self.keys("ctrl+n")
        self.resize(24, 12)
        self.keys("tab", "/")
        self.enter_text("match")
        self.keys("enter", "d", "y")
        self.assertEqual(self.info()["selected_id"], self.saved("Match old").stem)
        self.keys("d", "y")
        self.assertEqual(self.info()["matched_count"], 0)
        self.assertIsNone(self.info().get("selected_id"))
        self.keys("d")
        self.assertFalse(self.info()["confirm_delete"])
        self.keys("escape", "/")
        self.enter_text("missing")
        self.keys("enter")
        self.assertEqual(self.info()["mode"], "list")
        self.assertIsNone(self.info().get("selected_id"))
        self.saved("Hidden")

    def test_failed_delete_recovery_can_be_retried(self):
        self.keys("n")
        self.enter_text("Recover me")
        self.keys("escape", "d", "y")
        self.assertTrue(self.info()["can_undo_delete"])
        # Block draft creation even when running as root.
        parked = self.notes.with_name("parked")
        self.notes.rename(parked)
        self.notes.touch()
        self.keys("u")
        self.assertTrue(self.info().get("error"))
        self.assertTrue(self.info()["can_undo_delete"])
        self.notes.unlink()
        parked.rename(self.notes)
        self.keys("u")
        self.saved("Recover me")
        self.assertFalse(self.info()["can_undo_delete"])

    def test_tasks_do_not_modify_links_or_offscreen_text(self):
        text = "- [x](https://example.org)\n- [ ] Task\n" + "body\n" * 15
        self.keys("n")
        self.rex("send", "-b", self.pane, "--submit", "--", text[:-1], raw=True)
        self.keys("escape")
        note = self.saved(text)
        self.resize(40, 9)
        self.keys("end", "x")
        self.assertFalse(self.info()["dirty"])
        self.assertEqual(note.read_text(), text)
        self.keys("home", "x")
        self.wait(lambda: note.read_text() == text.replace("[ ] Task", "[x] Task"))
        self.keys("e", "ctrl+z", "ctrl+s")
        self.wait(lambda: note.read_text() == text)

    def test_search_filter_navigation_theme_and_help(self):
        self.keys("n")
        self.enter_text("Alpha note\nFirst body")
        self.keys("ctrl+s", "ctrl+n")
        self.enter_text("Beta journal\nSecond body")
        self.keys("escape")
        self.saved("Beta journal\nSecond body")
        self.assertEqual(self.info()["count"], 2)

        # Live filtering with / -> Enter opens Page 2 -> Esc returns to filtered list -> Esc clears.
        self.keys("/")
        self.assertTrue(self.info()["filter_mode"])
        self.enter_text("alpha")
        self.wait(lambda: self.info()["matched_count"] == 1)
        self.keys("enter")
        self.assertFalse(self.info()["filter_mode"])
        self.assertEqual(self.info()["mode"], "preview")
        self.wait(lambda: "Alpha note" in self.screen())
        self.keys("escape")
        self.assertEqual(self.info()["mode"], "list")
        self.assertEqual(self.info()["filter_query"], "alpha")
        self.keys("escape")
        self.wait(lambda: self.info()["filter_query"] == "")
        self.assertEqual(self.info()["matched_count"], 2)

        # Theme scheme cycle: auto -> dark -> light -> auto.
        self.assertEqual(self.info()["scheme"], "auto")
        self.keys("c")
        self.assertEqual(self.info()["scheme"], "dark")
        self.keys("c")
        self.assertEqual(self.info()["scheme"], "light")
        self.keys("c")
        self.assertEqual(self.info()["scheme"], "auto")

        # Help overlay toggle with ? and Esc.
        self.keys("shift+[Slash]")
        self.assertTrue(self.info()["help"])
        self.wait(lambda: "Shortcuts" in self.screen())
        self.keys("escape")
        self.assertFalse(self.info()["help"])
        self.wait(lambda: "Shortcuts" not in self.screen())

    def test_editor_undo_redo_smart_list_and_indent(self):
        # Opens on list; n enters editor; empty buffer Tab returns to list.
        self.assertEqual(self.info()["mode"], "list")
        self.keys("n")
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("tab")
        self.assertEqual(self.info()["mode"], "list")
        self.keys("n")
        self.assertEqual(self.info()["mode"], "edit")

        # Smart list continuation, empty-item exit, and Tab indent inside list.
        self.enter_text("- first")
        self.keys("enter")
        self.enter_text("second")
        self.keys("tab")
        self.keys("enter", "enter", "enter")
        self.enter_text("prose")
        self.keys("ctrl+s")
        note = self.saved("- first\n  - second\n\nprose")

        # Word delete (Ctrl+W) + Undo (Ctrl+Z) + Redo (Ctrl+Y).
        self.keys("ctrl+w")
        self.keys("ctrl+s")
        self.wait(lambda: note.read_text() == "- first\n  - second\n\n")
        self.keys("ctrl+z", "ctrl+s")
        self.wait(lambda: note.read_text() == "- first\n  - second\n\nprose")
        self.keys("ctrl+y", "ctrl+s")
        self.wait(lambda: note.read_text() == "- first\n  - second\n\n")

        # Ctrl+U deletes to start of line.
        self.enter_text("temp line")
        self.keys("ctrl+u", "ctrl+s")
        self.wait(lambda: note.read_text() == "- first\n  - second\n\n")

    def test_markdown_cards_checklist_toggle_and_undo_delete(self):
        text = ("# Heading\n\n---\n\n- [ ] Ship feature\n- [x] Write spec\n\n"
                "- Try hanging indent wrapping in a narrow split\n\n"
                "```lua\nlocal idea = \"Make space for one thought\"\n```\n")
        self.keys("n")
        self.rex("send", "-b", self.pane, "--submit", text[:-1], raw=True)
        self.keys("escape")
        note = self.saved(text)
        self.assertEqual(self.info()["mode"], "preview")
        self.wait(lambda: "Ship feature" in self.screen() and "☐" in self.screen())
        preview = self.screen()
        self.assertIn("☑", preview)
        self.assertIn("─" * 10, preview)
        self.assertIn("╭─ lua", preview)
        self.assertIn("╰─", preview)

        # Toggle first visible task checkbox with x and verify persistence.
        self.keys("x")
        self.wait(lambda: "- [x] Ship feature" in note.read_text())
        self.keys("x")
        self.wait(lambda: "- [ ] Ship feature" in note.read_text())

        # Narrow width keeps code-block border rail on wrapped continuation lines.
        self.resize(30, 24)
        self.wait(lambda: not self.info()["wide"])
        narrow = self.screen()
        code_lines = [line for line in narrow.splitlines() if "thought" in line]
        self.assertTrue(code_lines and all("│" in line for line in code_lines), narrow)

        # Delete from preview returns to list; u restores the note.
        self.keys("d", "y")
        self.wait(lambda: not note.exists())
        self.assertEqual(self.info()["mode"], "list")
        self.assertTrue(self.info()["can_undo_delete"])
        self.keys("u")
        restored = self.saved(text)
        self.assertFalse(self.info()["can_undo_delete"])
        self.assertTrue(restored.exists())

    def test_list_density_and_click_targets_across_resize(self):
        now = time.time()
        for i in range(1, 25):
            note = self.notes / f"note-{i:016d}.md"
            note.write_text(f"Title {i:02d}\nSummary {i:02d}")
            updated = now - i * 3600 - 1800
            os.utime(note, (updated, updated))
        self.keys("r")

        for cols, stride in [(146, 1), (87, 2), (88, 1)]:
            self.resize(cols, 24)
            self.wait(lambda: self.info()["last_width"] == cols)
            body = self.screen().splitlines()[1:-1]
            self.assertEqual(len(body), 22)
            for i in range(1, 22 // stride + 1):
                title, summary = body[(i - 1) * stride], body[i * stride - 1]
                self.assertIn(f"Title {i:02d}", title)
                self.assertEqual(title.rstrip("│┃").split()[-1], f"{i}h")
                self.assertIn(f"Summary {i:02d}", summary)
                for label in ("Edit", "Del"):
                    self.assertEqual(label in summary, i == 1, summary)

            # The scrollbar spans screen rows, even when each note takes two.
            self.assertTrue(body[-1].endswith(("│", "┃")))
            self.click_at(cols - 1, 22)
            self.assertIn("Title 24", self.screen().splitlines()[-1 - stride])
            self.click_at(cols - 1, 1)
            self.assertIn("Title 01", self.screen().splitlines()[1])

        self.click_text("Summary 22")
        self.assertEqual(self.info()["mode"], "preview")
        self.assertEqual(self.info()["selected_id"], f"note-{22:016d}")
        self.keys("escape")
        self.click_list_action("Edit")
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("escape", "escape")
        self.resize(30, 24)
        self.wait(lambda: self.info()["last_width"] == 30)
        self.click_list_action("Del")
        self.assertTrue(self.info()["confirm_delete"])
        self.assertEqual(self.info()["selected_id"], f"note-{22:016d}")

    def test_wide_list_text_and_action_columns(self):
        excerpt = "abcdefghij" * 13
        title = "1234567890" * 13
        (self.notes / "note-0000000000000001.md").write_text("Short\n" + excerpt)
        older = self.notes / "note-0000000000000002.md"
        older.write_text(title)
        updated = time.mktime((2020, 12, 13, 12, 0, 0, 0, 0, -1))
        os.utime(older, (updated, updated))
        self.resize(220)
        self.wait(lambda: self.info()["last_width"] == 220)
        self.keys("r")

        first = self.screen().splitlines()[1]
        self.assertIn("Short", first)
        self.assertIn(excerpt, first)
        self.assertTrue(first.endswith("now"), first)
        self.click_text("Edit", row=1)
        self.assertEqual(self.info()["mode"], "edit")
        self.keys("escape", "escape", "down")
        second = self.screen().splitlines()[2]
        self.assertIn(title, second)
        self.assertTrue(second.endswith("Dec 13"), second)
        for label in ("Edit", "Del"):
            self.assertEqual(first.index(label), second.index(label))
        self.click_text("Del", row=2)
        self.assertTrue(self.info()["confirm_delete"])
        self.assertEqual(self.info()["selected_id"], older.stem)

    def test_preview_and_editor_use_full_width_and_rewrap(self):
        text = "abcdefgh" * 17
        (self.notes / "note-0000000000000001.md").write_text(text + "\nNext line")
        self.keys("r")
        for mode in ("preview", "edit"):
            self.keys("enter")
            self.assertEqual(self.info()["mode"], mode)
            self.resize(146, 24)
            self.wait(lambda: self.info()["last_width"] == 146)
            wide = self.screen().splitlines()[1:-1]
            self.assertEqual(wide[0].strip(), text)
            self.assertLessEqual(wide[0].index(text), 5)
            self.assertEqual(wide[1].strip(), "Next line")
            if mode == "edit":
                self.click_at(wide[0].index(text) + 120, 1)
                self.assertEqual(self.info()["cursor"], 120)

            self.resize(80, 24)
            self.wait(lambda: self.info()["last_width"] == 80)
            narrow = self.screen().splitlines()[1:-1]
            self.assertEqual(narrow[0].strip() + narrow[1].strip(), text)
            self.assertEqual(narrow[2].strip(), "Next line")

    def test_two_page_list_detail_navigation_and_actions(self):
        # Empty state offers a clickable "+ New note" button.
        self.assertEqual(self.info()["mode"], "list")
        self.wait(lambda: "+ New note" in self.screen())
        self.click_text("+ New note")
        self.assertEqual(self.info()["mode"], "edit")

        self.enter_text("First note\nBody one")
        self.keys("ctrl+s", "escape")
        self.assertEqual(self.info()["mode"], "preview")
        note = self.saved("First note\nBody one")

        # Click Back in Page 2 header to return to Page 1 list.
        self.click_header("← Notes")
        self.assertEqual(self.info()["mode"], "list")

        # List selected row has clickable Edit and Del controls.
        self.click_list_action("Edit")
        self.assertEqual(self.info()["mode"], "edit")
        self.enter_text("!")
        self.keys("escape")
        self.assertEqual(self.info()["mode"], "preview")
        self.wait(lambda: note.read_text() == "First note\nBody one!")

        # Backspace returns to list; Enter opens preview.
        self.keys("backspace")
        self.assertEqual(self.info()["mode"], "list")
        self.keys("enter")
        self.assertEqual(self.info()["mode"], "preview")

        # Page 2 header Edit button -> edit -> Done returns to preview.
        self.click_header(" Edit ")
        self.assertEqual(self.info()["mode"], "edit")
        self.click_header(" Preview")
        self.assertEqual(self.info()["mode"], "preview")

        # Page 2 Del button -> clickable Cancel keeps note -> clickable Delete removes it.
        self.click_header(" Del")
        self.assertTrue(self.info()["confirm_delete"])
        self.click_text("Esc Cancel", row=len(self.screen().splitlines()) - 1)
        self.assertFalse(self.info()["confirm_delete"])
        self.assertTrue(note.exists())

        self.click_header(" Del")
        self.click_text("y Delete", row=len(self.screen().splitlines()) - 1)
        self.wait(lambda: not note.exists())
        self.assertEqual(self.info()["mode"], "list")
        self.assertTrue(self.info()["can_undo_delete"])

        # Click undo notice banner to restore.
        notice_row = len(self.screen().splitlines()) - 2
        self.click_text("u undo", row=notice_row)
        restored = self.saved("First note\nBody one!")
        self.assertFalse(self.info()["can_undo_delete"])

        # Delete via list inline Del button and restore via clickable footer Undo.
        self.click_list_action("Del")
        self.assertTrue(self.info()["confirm_delete"])
        self.click_text("y Delete", row=len(self.screen().splitlines()) - 1)
        self.wait(lambda: not restored.exists())
        self.assertTrue(self.info()["can_undo_delete"])
        self.click_text("Undo", row=len(self.screen().splitlines()) - 1)
        self.saved("First note\nBody one!")
        self.assertFalse(self.info()["can_undo_delete"])

    def test_narrow_widths_layout_and_mouse_hitboxes(self):
        samples = [
            ("note-0000000000000001.md",
             "# 周报：窄屏终端排版与跨会话同步复盘记录\n\n"
             "Keep the **first step** small.\n\n"
             "- [ ] 检查 32 列窄屏按钮对齐\n"
             "- Read [Rex guide](https://www.superlogical.com/rex/docs/customize/custom-ui)\n\n"
             "```lua\nlocal idea = \"Make space for one long thought\"\nprint(idea)\n```\n"),
            ("note-0000000000000002.md", "# Release checklist\nVerify zero-overlap hitboxes.\n"),
            ("note-0000000000000003.md", "# 山间散步\n路过松树林，录一段风声。\n"),
        ]
        now = time.time()
        for idx, (fname, body) in enumerate(samples):
            fp = self.notes / fname
            fp.write_text(body)
            os.utime(fp, (now - idx * 600, now - idx * 600))
        self.open_notes("palette")
        self.assertEqual(self.info()["mode"], "list")
        self.assertEqual(self.info()["count"], 3)

        for cols, rows in [(24, 12), (32, 20), (40, 24), (52, 24), (67, 30), (96, 30)]:
            self.resize(cols, rows)
            self.wait(lambda c=cols, r=rows: self.info()["last_width"] == c and self.info()["last_height"] == r)
            list_screen = self.screen()
            list_lines = list_screen.splitlines()
            for line in list_lines:
                self.assertLessEqual(self._cell_width(line), cols, f"LIST overflow at {cols}x{rows}: {line!r}")
            self.assertIn("+", list_lines[0], f"Missing + in list header at {cols}x{rows}: {list_lines[0]!r}")
            self.assertIn("Edit", list_screen, f"Missing Edit in list at {cols}x{rows}")
            self.assertIn("Del", list_screen, f"Missing Del in list at {cols}x{rows}")

            # Open Page 2 Preview
            self.keys("enter")
            self.assertEqual(self.info()["mode"], "preview")
            prev_lines = self.screen().splitlines()
            for line in prev_lines:
                self.assertLessEqual(self._cell_width(line), cols, f"PREV overflow at {cols}x{rows}: {line!r}")
            hdr = prev_lines[0]
            for ctrl in ("←", "Edit", "Del"):
                self.assertIn(ctrl, hdr, f"Missing {ctrl!r} in preview header at {cols}x{rows}: {hdr!r}")
            if cols == 32:
                self.resize(32, 26)
                self.wait(lambda: self.info()["last_height"] == 26)
                code_lines = [ln for ln in self.screen().splitlines() if "thought" in ln or "local idea" in ln]
                self.assertTrue(code_lines and all("│" in ln for ln in code_lines), self.screen())
                self.resize(32, 20)
                self.wait(lambda: self.info()["last_height"] == 20)

            self.keys("escape")
            self.assertEqual(self.info()["mode"], "list")

        # Click real buttons from captured coordinates at narrow and medium widths.
        for cols, rows in [(24, 12), (32, 20), (67, 30)]:
            self.resize(cols, rows)
            self.wait(lambda c=cols, r=rows: self.info()["last_width"] == c and self.info()["last_height"] == r)
            self.keys("enter")
            self.assertEqual(self.info()["mode"], "preview")
            self.click_header("Edit")
            self.assertEqual(self.info()["mode"], "edit", f"Edit click failed at {cols}x{rows}")
            if cols >= 54:
                self.click_header("← Notes")
                self.assertEqual(self.info()["mode"], "list", f"Back-to-list from edit failed at {cols}x{rows}")
                self.keys("enter", "e")
                self.assertEqual(self.info()["mode"], "edit")
                self.click_header(" Preview")
                self.assertEqual(self.info()["mode"], "preview", f"Preview click from edit failed at {cols}x{rows}")
            else:
                self.click_header("←")
                self.assertEqual(self.info()["mode"], "preview", f"Back-from-edit click failed at {cols}x{rows}")
            self.click_header("Del")
            self.assertTrue(self.info()["confirm_delete"], f"Del click failed at {cols}x{rows}")
            cancel_row = len(self.screen().splitlines()) - 1
            self.click_text("Esc", row=cancel_row)
            self.assertFalse(self.info()["confirm_delete"], f"Cancel click failed at {cols}x{rows}")
            self.click_header("←")
            self.assertEqual(self.info()["mode"], "list", f"Back-to-list click failed at {cols}x{rows}")

        # Help overlay fits cleanly at narrow widths.
        for cols, rows in [(24, 12), (32, 20)]:
            self.resize(cols, rows)
            self.wait(lambda c=cols, r=rows: self.info()["last_width"] == c and self.info()["last_height"] == r)
            self.keys("shift+[Slash]")
            self.assertTrue(self.info()["help"])
            for line in self.screen().splitlines():
                self.assertLessEqual(self._cell_width(line), cols, f"HELP overflow at {cols}x{rows}: {line!r}")
            self.keys("escape")
            self.assertFalse(self.info()["help"])

    def test_notes_ui_and_editing_regressions(self):
        self.resize(80, 20)
        self.wait(lambda: self.info()["last_width"] == 80)
        self.keys("n")
        # CJK typing coalesces into a single undo snapshot.
        self.enter_text("你")
        self.enter_text("好")
        self.enter_text("，")
        self.enter_text("世")
        self.enter_text("界")
        # Ctrl+W stops at CJK punctuation '，' instead of deleting the whole sentence.
        self.keys("ctrl+w")
        self.assertEqual(self.info()["cursor"], len("你好，".encode("utf-8")))
        self.keys("ctrl+z")
        self.assertEqual(self.info()["cursor"], len("你好，世界".encode("utf-8")))
        self.keys("ctrl+z")
        self.assertEqual(self.info()["cursor"], 0)
        # Multi-line note + edit-mode wheel scrolls viewport without moving cursor.
        self.enter_text("\n".join(f"line {i}" for i in range(1, 40)))
        end_cursor = self.info()["cursor"]
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": self.pane,
            "event": {"type": "mouse", "payload": {"kind": "wheel", "dy": -3, "x": 10, "y": 5}},
        }), raw=True)
        self.assertEqual(self.info()["cursor"], end_cursor)
        # Delete-confirm footer at w=34 keeps "y Delete" intact without collision.
        self.keys("ctrl+s", "escape")
        self.assertEqual(self.info()["mode"], "preview")
        self.resize(34, 12)
        self.wait(lambda: self.info()["last_width"] == 34)
        self.keys("d")
        footer = self.screen().splitlines()[-1]
        self.assertIn("y Delete", footer)
        self.assertIn("Esc Cancel", footer)
        self.keys("escape")
        # Paste works in filter mode (send paste event without trailing submit enter closing filter).
        self.keys("escape", "/")
        self.assertTrue(self.info()["filter_mode"])
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": self.pane,
            "event": {"type": "paste", "payload": {"text": "line 1\n"}},
        }), raw=True)
        self.assertEqual(self.info()["filter_query"], "line 1 ")

    def test_refresh_bypasses_stat_cache_same_size_and_mtime_ns(self):
        self.resize(80, 20)
        self.wait(lambda: self.info()["last_width"] == 80)
        self.keys("n")
        self.enter_text("old")
        self.keys("ctrl+s", "escape", "escape")
        self.assertEqual(self.info()["mode"], "list")
        self.keys("r")
        note_files = list(self.notes.glob("note-*.md"))
        self.assertEqual(len(note_files), 1)
        fp = note_files[0]
        st = fp.stat()
        fp.write_text("new")
        os.utime(fp, ns=(st.st_atime_ns, st.st_mtime_ns))
        # Press r twice in list mode; forced refresh must bypass (mtime, size) cache.
        self.keys("r", "r", "enter")
        self.assertEqual(self.info()["mode"], "preview")
        self.assertIn("new", self.screen())
        self.assertNotIn("old", self.screen())
        # Editing and saving against the refreshed baseline succeeds without conflict.
        self.keys("e")
        self.enter_text("!")
        self.keys("ctrl+s")
        self.assertFalse(self.info().get("error"))
        self.assertEqual(fp.read_text(), "new!")
        # Dirty-draft conflict protection remains intact when reopening Notes triggers refresh.
        self.enter_text("local")
        fp.write_text("ext!")
        self.rex("do", "rexue_notes", "--origin", "palette", "-s", self.sid, "-b", self.bid,
                 failure="Note changed on disk")
        self.assertTrue(self.info().get("error"))
        self.assertTrue(self.info()["dirty"])
        self.assertIn("new!local", self.screen())
        self.assertEqual(fp.read_text(), "ext!")

    def test_wheel_scroll_and_vertical_key_unpin(self):
        self.resize(80, 12)
        self.wait(lambda: self.info()["last_width"] == 80 and self.info()["last_height"] == 12)
        self.keys("n")
        body = "\n".join(f"line-{i:02d}" for i in range(1, 40))
        self.rex("api", "call", "block.event", json.dumps({
            "session_id": self.sid, "block_id": self.pane,
            "event": {"type": "paste", "payload": {"text": body}},
        }), raw=True)
        end_cursor = self.info()["cursor"]
        self.assertIn("line-39", self.screen())
        # Real SGR wheel-up sequence scrolls viewport up without moving cursor.
        self.rex("send", "-s", self.sid, "-b", self.pane, "\x1b[<64;10;5M", raw=True)
        self.wait(lambda: "line-39" not in self.screen())
        self.assertEqual(self.info()["cursor"], end_cursor)
        # Pressing Up unpins viewport so line-38 becomes visible with cursor.
        self.keys("up")
        self.wait(lambda: "line-38" in self.screen())
        self.assertLess(self.info()["cursor"], end_cursor)
        # Wheel up then Down also unpins viewport back to cursor.
        self.rex("send", "-s", self.sid, "-b", self.pane, "\x1b[<64;10;5M", raw=True)
        self.wait(lambda: "line-38" not in self.screen())
        self.keys("down")
        self.wait(lambda: "line-39" in self.screen())
        # Wheel up then PageUp unpins and scrolls upward with cursor.
        self.rex("send", "-s", self.sid, "-b", self.pane, "\x1b[<64;10;5M", raw=True)
        self.keys("pageup")
        self.wait(lambda: "line-29" in self.screen() or "line-28" in self.screen())
        # Wheel down then PageDown unpins and brings viewport back to bottom.
        self.rex("send", "-s", self.sid, "-b", self.pane, "\x1b[<65;10;5M", raw=True)
        self.keys("pagedown")
        self.wait(lambda: "line-39" in self.screen())


class RexueDiff(RexueBase):
    def setUp(self):
        super().setUp()
        self.wait_for_diff_plugin()

    def open_diff(self, bid=None, failure=None):
        res = self.invoke(action="diff", bid=bid, failure=failure)
        if failure:
            return res
        return res["created"]

    def diff_info(self, diff_bid):
        return json.loads(self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "info", raw=True))

    def diff_refresh(self, diff_bid):
        return json.loads(self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "refresh", raw=True))

    def diff_resize(self, diff_bid, columns=120, rows=32):
        payload = json.dumps({"columns": columns, "rows": rows})
        self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "resize", payload, raw=True)

    def set_diff_theme(self, diff_bid, **theme):
        self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "set_theme", json.dumps(theme), raw=True)

    def auto_vt(self, diff_bid):
        vt = self.capture(diff_bid, fmt="vt")
        self.assertNotIn("\x1b[38;2;", vt)
        self.assertNotIn("\x1b[48;", vt.splitlines()[0])
        return vt

    def vt_styles(self, vt, token):
        # Rex separates styled runs with an SGR reset.
        prefix = re.compile(r"(?:\x1b\[[\d;]+m)*" + re.escape(token))
        styles = [set(re.findall(r"\x1b\[([\d;]+)m", run))
                  for run in vt.split("\x1b[0m") if prefix.match(run)]
        self.assertTrue(styles, f"Missing VT token {token!r}")
        return styles

    def assert_ansi_fg(self, vt, token, index):
        for style in self.vt_styles(vt, token):
            self.assertIn(f"38;5;{index}", style, token)

    def send_keys(self, diff_bid, *keys):
        self.rex("block", "send-key", "-s", self.sid, "-b", diff_bid, *keys, raw=True)

    def capture(self, diff_bid, fmt="text"):
        return self.rex("capture", "-s", self.sid, "-b", diff_bid, "--format=" + fmt, "--trim", raw=True)

    def wait_info(self, diff_bid, pred, timeout=8, render=True, size=(120, 32)):
        last = {}
        resized = False

        def check():
            nonlocal last, resized
            if render and not resized:
                self.diff_resize(diff_bid, size[0], size[1])
                resized = True
            last = self.diff_info(diff_bid)
            return pred(last)
        try:
            self.wait(check, timeout=timeout)
        except AssertionError:
            self.fail(f"Diff info predicate timed out; last info={last!r}")
        return last

    def wait_capture(self, diff_bid, pred, fmt="text", timeout=8):
        last = ""

        def check():
            nonlocal last
            last = self.capture(diff_bid, fmt=fmt)
            return pred(last)
        try:
            self.wait(check, timeout=timeout)
        except AssertionError:
            self.fail(f"Diff capture predicate timed out; last screen:\n{last}")
        return last

    def find_split_order(self, window_id):
        snap = self.snapshot()
        win = next(w for w in snap["windows"] if w["window_id"] == window_id)
        for layer in win.get("layers", []):
            node = layer.get("layout") or layer
            found = self._walk_horizontal(node)
            if found:
                return found
        # Fallback: inspect flat block list order inside layers.
        blocks = []
        for layer in win.get("layers", []):
            for b in layer.get("blocks", []):
                blocks.append((b["block_id"], b.get("flavor")))
        return blocks

    def _walk_horizontal(self, node):
        if not isinstance(node, dict):
            return None
        if node.get("direction") == "horizontal" and node.get("children"):
            out = []
            for ch in node["children"]:
                bid = ch.get("block_id") or (ch.get("block") or {}).get("block_id")
                if bid:
                    out.append(bid)
            if len(out) >= 2:
                return out
        for key in ("children", "first", "second"):
            val = node.get(key)
            if isinstance(val, list):
                for item in val:
                    res = self._walk_horizontal(item)
                    if res:
                        return res
            elif isinstance(val, dict):
                res = self._walk_horizontal(val)
                if res:
                    return res
        return None

    def select_file(self, diff_bid, target_path, max_steps=20):
        info = self.diff_info(diff_bid)
        if info.get("selected_path") == target_path:
            return info
        for _ in range(max_steps):
            self.send_keys(diff_bid, "n")
            time.sleep(0.05)
            info = self.diff_info(diff_bid)
            if info.get("selected_path") == target_path:
                return info
        self.fail(f"Could not select {target_path!r}; last selected={info.get('selected_path')!r}")

    def test_open_from_root_subdir_worktree_and_reuse(self):
        (self.main / "tracked").write_text("fixture\nchanged\n")
        orig_win = self.focus()[0]
        created = self.open_diff()
        self.assertFalse(created.get("reused"))
        diff_bid = created["block_ids"][0]
        snap = self.snapshot()
        win = next(w for w in snap["windows"] if any(
            b["block_id"] == diff_bid for layer in w.get("layers", []) for b in layer.get("blocks", [])
        ))
        self.assertEqual(win["window_id"], orig_win)
        info = self.wait_info(diff_bid, lambda d: d.get("file_count") == 1 and d.get("last_width", 0) > 0)
        self.assertEqual(info["repo"], str(self.main.resolve()))

        # Confirm right split placement relative to invoking terminal pane.
        snap = self.snapshot()
        win = next(w for w in snap["windows"] if w["window_id"] == orig_win)
        all_blocks = [b for layer in win.get("layers", []) for b in layer.get("blocks", [])]
        self.assertEqual(len(all_blocks), 2)
        diff_block = next(b for b in all_blocks if b["block_id"] == diff_bid)
        self.assertEqual(diff_block.get("flavor"), "com.rexue.diff.view")
        order = self.find_split_order(orig_win)
        if order and all(isinstance(x, str) for x in order):
            self.assertEqual(order, [self.bid, diff_bid])
        elif order:
            self.assertEqual([x[0] for x in order], [self.bid, diff_bid])

        # Re-invoking from root reuses and refreshes existing block.
        before_refresh = info["refresh_count"]
        reused = self.open_diff()
        self.assertTrue(reused.get("reused"))
        self.assertTrue(reused.get("refreshed"))
        self.assertEqual(reused["block_ids"], [diff_bid])
        after_info = self.diff_info(diff_bid)
        self.assertGreater(after_info["refresh_count"], before_refresh)

        # Invoking from a subdirectory of the same repo reuses the same diff block.
        sub = self.main / "nested/dir"
        sub.mkdir(parents=True)
        self.rex("send", "--submit", "-b", self.bid, "cd nested/dir", raw=True)
        self.ready(self.bid, sub)
        reused_sub = self.open_diff()
        self.assertTrue(reused_sub.get("reused"))
        self.assertEqual(reused_sub["block_ids"], [diff_bid])

        # Linked worktree in a separate tab opens its own diff block for that worktree.
        wt = self.home / "wt-diff"
        self.git("worktree", "add", "-q", "-b", "wt-diff", wt)
        (wt / "tracked").write_text("wt change\n")
        wt_tab = self.rex("window", "new", "wt-diff", "-s", self.sid, "-c", wt)
        wt_bid = wt_tab["block_ids"][0]
        self.ready(wt_bid, wt)
        wt_created = self.open_diff(bid=wt_bid)
        self.assertFalse(wt_created.get("reused"))
        wt_diff_bid = wt_created["block_ids"][0]
        self.assertNotEqual(wt_diff_bid, diff_bid)
        wt_info = self.wait_info(wt_diff_bid, lambda d: d.get("repo") == str(wt.resolve()))
        self.assertEqual(wt_info["file_count"], 1)

        # Re-invoking from worktree reuses worktree diff block.
        wt_reused = self.open_diff(bid=wt_bid)
        self.assertTrue(wt_reused.get("reused"))
        self.assertEqual(wt_reused["block_ids"], [wt_diff_bid])

        # Re-invoking from main repo tab reuses main repo diff block across tabs.
        main_reused = self.open_diff(bid=self.bid)
        self.assertTrue(main_reused.get("reused"))
        self.assertEqual(main_reused["block_ids"], [diff_bid])
        self.assertEqual(main_reused["window_id"], orig_win)

    def test_non_git_directory_error(self):
        plain = self.home / "not-a-repo"
        plain.mkdir()
        plain_tab = self.rex("window", "new", "plain", "-s", self.sid, "-c", plain)
        plain_bid = plain_tab["block_ids"][0]
        self.ready(plain_bid, plain)
        self.open_diff(bid=plain_bid, failure="git repository")
        snap = self.snapshot()
        win = next(w for w in snap["windows"] if w["window_id"] == plain_tab["window_id"])
        blocks = [b for layer in win.get("layers", []) for b in layer.get("blocks", [])]
        self.assertEqual(len(blocks), 1)

    def test_git_states_grouping_and_readonly(self):
        # Seed committed files for M, D, R, binary, mode-only, and CJK+space.
        (self.main / "src").mkdir()
        (self.main / "docs").mkdir()
        (self.main / "scripts").mkdir()
        (self.main / "assets").mkdir()
        (self.main / "notes").mkdir()

        (self.main / "src/app.lua").write_text("line1\nline2\nline3\n")
        (self.main / "docs/obsolete.txt").write_text("remove me\n")
        (self.main / "src/old.lua").write_text("return 42\n")
        (self.main / "scripts/run.sh").write_text("#!/bin/sh\necho ok\n")
        (self.main / "assets/sample.bin").write_bytes(b"\x00\x01\x02\x03binary\x00")
        (self.main / "docs/中文 笔记.md").write_text("第一行\n第二行\n")
        self.git("add", ".", cwd=self.main)
        self.commit(self.main, "seed")

        # Create all requested states.
        (self.main / "src/app.lua").write_text("line1\nline2 changed\nline3\n")  # M unstaged
        (self.main / "src/added.lua").write_text("return true\n")
        self.git("add", "src/added.lua", cwd=self.main)  # A staged
        (self.main / "docs/obsolete.txt").unlink()  # D unstaged
        self.git("mv", "src/old.lua", "src/new.lua", cwd=self.main)  # R staged
        (self.main / "notes/untracked.txt").write_text("hello untracked\n")  # ??
        (self.main / "assets/sample.bin").write_bytes(b"\x00\xff\xfe\x00updated\x00")  # binary
        (self.main / "scripts/run.sh").chmod(0o755)  # mode-only
        (self.main / "docs/中文 笔记.md").write_text("第一行\n第二行 修改\n")  # CJK + space

        # Snapshot Git index and worktree status before opening Diff.
        before_status = self.git_bytes("status", "--porcelain=v2", "-z", "--untracked-files=all")
        before_diff = self.git_bytes("diff")
        before_cached = self.git_bytes("diff", "--cached")
        before_stage = self.git_bytes("ls-files", "--stage")

        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("file_count") == 8 and d.get("last_width", 0) > 0)
        self.assertEqual(info["scope"], "grouped")
        self.assertEqual(info["group_count"], 3)
        self.assertFalse(info["flat"])
        self.assertTrue(info["show_sidebar"])

        screen = self.wait_capture(diff_bid, lambda s: "Staged Changes" in s and "Changes" in s)
        self.assertIn("Untracked Files", screen)
        self.assertIn("??", screen)
        self.assertIn("bin", screen)
        # Verify CJK filename is visible (either full or truncated prefix if sidebar narrow).
        self.assertTrue("中文" in screen or "笔记" in screen, f"CJK filename missing:\n{screen}")

        # Toggle to combined mode (HEAD vs Working Tree).
        self.send_keys(diff_bid, "m")
        comb = self.wait_info(diff_bid, lambda d: d.get("scope") == "combined")
        self.assertEqual(comb["group_count"], 1)
        comb_screen = self.wait_capture(diff_bid, lambda s: "Uncommitted Changes" in s or "combined" in s)
        self.assertIn("combined", comb_screen)

        # Toggle back to grouped, toggle tree/flat, toggle sidebar off/on.
        self.send_keys(diff_bid, "m")
        self.wait_info(diff_bid, lambda d: d.get("scope") == "grouped")

        self.send_keys(diff_bid, "t")
        self.wait_info(diff_bid, lambda d: d.get("flat") is True)
        self.send_keys(diff_bid, "t")
        self.wait_info(diff_bid, lambda d: d.get("flat") is False)

        self.send_keys(diff_bid, "b")
        self.wait_info(diff_bid, lambda d: d.get("show_sidebar") is False)
        self.send_keys(diff_bid, "b")
        self.wait_info(diff_bid, lambda d: d.get("show_sidebar") is True)

        # Select binary file and mode-only file.
        self.select_file(diff_bid, "assets/sample.bin")
        bin_info = self.diff_info(diff_bid)
        self.assertTrue(bin_info["binary"])
        bin_screen = self.wait_capture(diff_bid, lambda s: "binary" in s.lower() or "Binary" in s)
        self.assertIn("binary", bin_screen.lower())

        self.select_file(diff_bid, "scripts/run.sh")
        mode_screen = self.wait_capture(diff_bid, lambda s: "100644" in s or "100755" in s or "mode" in s.lower())
        self.assertTrue("100644" in mode_screen or "100755" in mode_screen, mode_screen)

        # Verify read-only guarantee: zero index/worktree mutation.
        self.assertEqual(self.git_bytes("status", "--porcelain=v2", "-z", "--untracked-files=all"), before_status)
        self.assertEqual(self.git_bytes("diff"), before_diff)
        self.assertEqual(self.git_bytes("diff", "--cached"), before_cached)
        self.assertEqual(self.git_bytes("ls-files", "--stage"), before_stage)

    def test_empty_clean_repo_and_unborn_head(self):
        # Clean repo (self.main has no modifications).
        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("last_width", 0) > 0 and d.get("refresh_count", 0) >= 1)
        self.assertEqual(info["file_count"], 0)
        self.assertIsNone(info.get("error"))
        screen = self.wait_capture(diff_bid, lambda s: "No changes" in s or "clean" in s.lower())
        self.assertTrue("No changes" in screen or "clean" in screen.lower(), screen)

        # Unborn HEAD repo (no commit yet).
        unborn = self.home / "unborn"
        unborn.mkdir()
        self.git("init", "-q", "-b", "main", cwd=unborn)
        (unborn / "staged.lua").write_text("local x = 1\n")
        self.git("add", "staged.lua", cwd=unborn)
        (unborn / "untracked.lua").write_text("local y = 2\n")
        utab = self.rex("window", "new", "unborn", "-s", self.sid, "-c", unborn)
        ubid = utab["block_ids"][0]
        self.ready(ubid, unborn)
        udiff = self.open_diff(bid=ubid)["block_ids"][0]
        uinfo = self.wait_info(udiff, lambda d: d.get("unborn") is True and d.get("file_count") == 2)
        self.assertIsNone(uinfo.get("error"))
        self.send_keys(udiff, "m")
        ucomb = self.wait_info(udiff, lambda d: d.get("scope") == "combined")
        self.assertEqual(ucomb["file_count"], 2)
        self.assertIsNone(ucomb.get("error"))

    def assert_matches_manual_refresh(self, bid, screen):
        self.diff_refresh(bid)
        # Refresh can clear transient messages in the footer.
        self.assertEqual(self.capture(bid).splitlines()[:-1], screen.splitlines()[:-1])

    def test_diff_auto_refresh_same_stats_and_cached_preview(self):
        tracked = self.main / "tracked"
        middle = "".join(f"context {i}\n" for i in range(60))
        tracked.write_text(f"start\n{middle}end\n")
        self.git("add", "tracked")
        self.commit(self.main)
        tracked.write_text(f"changed\n{middle}revision00\n")
        other = self.main / "other.txt"
        other.write_text("cached-old\n")
        bid = self.open_diff()["block_ids"][0]
        self.diff_resize(bid)
        self.wait_capture(bid, lambda s: "revision00" in s)
        self.send_keys(bid, "n")
        self.wait_capture(bid, lambda s: "cached-old" in s)
        self.send_keys(bid, "p")
        self.wait_capture(bid, lambda s: "revision00" in s)
        self.send_keys(bid, "/", "t", "r", "a", "c", "k", "enter", "z", "shift+g")
        before = self.wait_info(bid, lambda d: d["expanded_fold_count"] and d["diff_scroll"] > 1, render=False)
        self.assertNotIn("other.txt", self.capture(bid))
        self.rex("focus", self.bid, raw=True)

        # Only the bytes change. Preserve mtime too, as some editors do.
        stamp = tracked.stat()
        temp = self.home / "replacement"
        temp.write_text(f"changed\n{middle}revision01\n")
        os.utime(temp, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
        temp.replace(tracked)
        self.wait_capture(bid, lambda s: "revision01" in s and "revision00" not in s)
        for i in range(2, 20):
            tracked.write_text(f"changed\n{middle}revision{i:02d}\n")
        screen = self.wait_capture(bid, lambda s: "revision19" in s)
        self.assertNotIn("other.txt", screen)
        after = self.diff_info(bid)
        for key in ("selected_key", "focus", "diff_cursor", "diff_scroll", "expanded_fold_count", "tree_row_count"):
            self.assertEqual(after[key], before[key], key)
        self.assertEqual(self.focus()[1], self.bid)
        time.sleep(1.2)  # Cross two idle polls without sending any input.
        self.assertEqual(self.diff_info(bid)["refresh_count"], after["refresh_count"])

        # A change to the inactive file alone must invalidate its warm preview.
        other.write_text("cached-new\n")
        self.wait_info(bid, lambda d: d["refresh_count"] > after["refresh_count"], render=False)
        self.send_keys(bid, "esc", "n")
        screen = self.wait_capture(bid, lambda s: "cached-new" in s and "cached-old" not in s)
        self.assert_matches_manual_refresh(bid, screen)

    def test_diff_auto_refresh_rotates_through_inactive_files(self):
        for i in range(600):
            (self.main / f"item{i:03d}").write_text("old-text\n")
        bid = self.open_diff()["block_ids"][0]
        self.diff_resize(bid)
        self.wait_capture(bid, lambda s: "old-text" in s)
        before = self.diff_info(bid)
        self.assertEqual(before["selected_path"], "item000")
        # The file is beyond the first batch. No keypress or resize before detection.
        (self.main / "item599").write_text("new-text\n")
        self.wait_info(bid, lambda d: d["refresh_count"] > before["refresh_count"], render=False)
        self.assertIn("old-text", self.capture(bid))
        self.send_keys(bid, "/", "5", "9", "9", "enter")
        self.wait_capture(bid, lambda s: "new-text" in s)
        (self.main / "item599").write_text("now-live\n")
        self.wait_capture(bid, lambda s: "now-live" in s)

    def test_diff_auto_refresh_git_states_and_combined(self):
        bid = self.open_diff()["block_ids"][0]
        self.diff_resize(bid)
        self.wait_capture(bid, lambda s: "No changes" in s)
        (self.main / "tracked").write_text("external-edit\n")
        self.wait_capture(bid, lambda s: "external-edit" in s and "Staging Area → Working Tree" in s)
        self.git("add", "tracked")
        self.wait_capture(bid, lambda s: "Staged Changes" in s and "external-edit" in s)
        self.git("restore", "--staged", "--worktree", "tracked")
        self.wait_capture(bid, lambda s: "No changes" in s and "external-edit" not in s)

        self.send_keys(bid, "m")
        self.wait_info(bid, lambda d: d["scope"] == "combined", render=False)
        new = self.main / "new.txt"
        new.write_text("new-content\n")
        self.wait_capture(bid, lambda s: "new.txt" in s and "new-content" in s)
        new.rename(self.main / "renamed.txt")
        screen = self.wait_capture(bid, lambda s: "renamed.txt" in s and "new.txt" not in s and "new-content" in s)
        self.assert_matches_manual_refresh(bid, screen)
        self.git("add", "renamed.txt")
        self.commit(self.main)
        self.wait_capture(bid, lambda s: "No changes" in s and "renamed.txt" not in s)
        (self.main / "renamed.txt").unlink()
        self.wait_capture(bid, lambda s: "renamed.txt" in s and "- new-content" in s)

    def test_diff_view_gutters_word_edits_folds_nav_refresh(self):
        lines = [f"local line_{i} = {i}" for i in range(1, 51)]
        lines[2] = 'local greeting = "hello world"'
        lines[47] = "local ending = 100"
        (self.main / "multi.lua").write_text("\n".join(lines) + "\n")
        (self.main / "other.lua").write_text("alpha = 1\n")
        self.git("add", "multi.lua", "other.lua", cwd=self.main)
        self.commit(self.main, "multi")

        changed = list(lines)
        changed[2] = 'local greeting = "hello rexue"'
        changed[47] = "local ending = 200"
        (self.main / "multi.lua").write_text("\n".join(changed) + "\n")
        (self.main / "other.lua").write_text("alpha = 2\n")

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 2 and d.get("last_width", 0) > 0)
        self.select_file(diff_bid, "multi.lua")
        info = self.wait_info(diff_bid, lambda d: d.get("hunk_count", 0) >= 2)
        collapsed_rows = info["view_row_count"]

        screen = self.wait_capture(diff_bid, lambda s: "unchanged line" in s)
        self.assertIn("│", screen)
        self.assertIn("hello world", screen)
        self.assertIn("hello rexue", screen)

        # Switch from default "auto" (adaptive TrueColor) to "ansi" to verify terminal red/green ANSI slots.
        self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "set_scheme", json.dumps({"scheme": "ansi"}), raw=True)
        self.wait_info(diff_bid, lambda d: d.get("scheme") == "ansi", render=False)
        vt = self.auto_vt(diff_bid)
        self.assertEqual(self.vt_styles(vt, "- "), [{"1", "38;5;9", "48;2;42;13;25"}] * 2)
        self.assertEqual(self.vt_styles(vt, "+ "), [{"1", "38;5;10", "48;2;7;36;29"}] * 2)
        self.assertEqual(self.vt_styles(vt, " line_1 = "), [set()])
        header = vt.splitlines()[0]
        self.assert_ansi_fg(header, "-2", 9)
        self.assert_ansi_fg(header, "+2", 10)

        # Collapse and re-expand the group header in the file list via Enter.
        self.send_keys(diff_bid, "g")
        time.sleep(0.05)
        rows_open = self.diff_info(diff_bid)["tree_row_count"]
        self.send_keys(diff_bid, "enter")
        rows_collapsed = self.wait_info(diff_bid, lambda d: d.get("tree_row_count", rows_open) < rows_open, render=False)["tree_row_count"]
        self.assertEqual(rows_collapsed, 1)
        self.send_keys(diff_bid, "enter")
        self.wait_info(diff_bid, lambda d: d.get("tree_row_count") == rows_open, render=False)
        self.select_file(diff_bid, "multi.lua")

        # Switch focus to diff pane and jump hunks with ] and [.
        self.send_keys(diff_bid, "tab")
        self.wait_info(diff_bid, lambda d: d.get("focus") == "diff", render=False)
        self.send_keys(diff_bid, "]")
        h2 = self.wait_info(diff_bid, lambda d: d.get("current_hunk") == 2)
        self.assertEqual(h2["current_hunk"], 2)
        self.send_keys(diff_bid, "[")
        h1 = self.wait_info(diff_bid, lambda d: d.get("current_hunk") == 1)
        self.assertEqual(h1["current_hunk"], 1)

        # Expand single fold via keyboard (move cursor down until on fold row, then Enter).
        for _ in range(12):
            self.send_keys(diff_bid, "j")
            time.sleep(0.03)
            cur_info = self.diff_info(diff_bid)
            prev_exp = cur_info["expanded_fold_count"]
            self.send_keys(diff_bid, "enter")
            time.sleep(0.04)
            after_enter = self.diff_info(diff_bid)
            if after_enter["expanded_fold_count"] > prev_exp:
                break
        else:
            self.fail("Could not expand a fold row via Enter")
        self.assertGreater(after_enter["view_row_count"], collapsed_rows)

        # Collapse that fold back with Space.
        self.send_keys(diff_bid, "space")
        after_space = self.wait_info(diff_bid, lambda d: d.get("expanded_fold_count") == 0)
        self.assertEqual(after_space["view_row_count"], collapsed_rows)

        # Expand all and collapse all folds via z.
        self.send_keys(diff_bid, "z")
        expanded_all = self.wait_info(diff_bid, lambda d: d.get("expanded_fold_count", 0) >= 1)
        self.assertGreater(expanded_all["view_row_count"], collapsed_rows)
        self.send_keys(diff_bid, "z")
        recollapsed = self.wait_info(diff_bid, lambda d: d.get("expanded_fold_count") == 0)
        self.assertEqual(recollapsed["view_row_count"], collapsed_rows)

        # Horizontal scroll with l, shift+l (L), and reset with 0.
        self.send_keys(diff_bid, "l")
        self.wait_info(diff_bid, lambda d: d.get("hscroll") == 4, render=False)
        self.send_keys(diff_bid, "shift+l")
        self.wait_info(diff_bid, lambda d: d.get("hscroll") == 20, render=False)
        self.send_keys(diff_bid, "0")
        self.wait_info(diff_bid, lambda d: d.get("hscroll") == 0, render=False)

        # Help overlay toggle with ? (shift+/) and Esc.
        self.send_keys(diff_bid, "shift+[Slash]")
        self.wait_capture(diff_bid, lambda s: "Keyboard Shortcuts" in s)
        self.send_keys(diff_bid, "esc")
        self.wait_capture(diff_bid, lambda s: "Keyboard Shortcuts" not in s)

        # File switching with p / n.
        self.send_keys(diff_bid, "n")
        self.wait_info(diff_bid, lambda d: d.get("selected_path") == "other.lua")
        self.send_keys(diff_bid, "p")
        self.wait_info(diff_bid, lambda d: d.get("selected_path") == "multi.lua")

        # Even if an automatic poll sees the new file first, check the key's own effect.
        before_ref = self.diff_info(diff_bid)["refresh_count"]
        (self.main / "brand_new.txt").write_text("freshly added\n")
        self.send_keys(diff_bid, "r")
        self.wait_info(diff_bid, lambda d: d["refresh_count"] > before_ref and d["file_count"] == 3, render=False)
        self.wait_capture(diff_bid, lambda s: "Refreshed" in s)

    def test_sbs_independent_gutters_and_offset_word_edits(self):
        short = ["use std::fmt;", "const TIMEOUT: u64 = 1200;", "fn dispatch() {}"]
        long = [short[0], "// Request timeout", "// In milliseconds", "const TIMEOUT: u64 = 2400;", short[-1]]
        cases = [("insert.rs", short, long, "+3 -1"),
                 ("remove.rs", long, short, "+1 -3")]
        for path, old, *_ in cases:
            (self.main / path).write_text("\n".join(old) + "\n")
        self.git("add", "insert.rs", "remove.rs")
        self.commit(self.main, "Rust constants")
        head = self.git("rev-parse", "--short", "HEAD")
        for path, _, new, *_ in cases:
            (self.main / path).write_text("\n".join(new) + "\n")

        width = 164
        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("effective_layout") == "sbs", size=(width, 32))
        self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "set_scheme", json.dumps({"scheme": "ansi"}), raw=True)
        self.wait_info(diff_bid, lambda d: d.get("scheme") == "ansi", render=False)
        self.send_keys(diff_bid, "m", "b")
        self.wait_info(diff_bid, lambda d: d["scope"] == "combined" and not d["show_sidebar"], render=False)
        for path, old, new, stats in cases:
            with self.subTest(path=path):
                self.select_file(diff_bid, path)
                screen = self.wait_capture(diff_bid, lambda s: path in s and short[0] in s)
                lines = screen.splitlines()
                self.assertIn(stats, lines[0])
                self.assertRegex(lines[1], rf"HEAD · {head}.*Working Tree")
                self.assertNotIn("···", screen)

                # Both panes keep standard left-aligned gutters and stay horizontally aligned with dot-hatch spacers.
                rows = lines
                start = next(i for i, row in enumerate(rows) if short[0] in row)
                left_half_0 = rows[start][:width // 2]
                right_half_0 = rows[start][width // 2:]
                self.assertRegex(left_half_0, rf"\b1\s+{re.escape(short[0])}")
                self.assertRegex(right_half_0, rf"\b1\s+{re.escape(short[0])}")
                # Verify aligned spacer rows appear opposite the two extra lines.
                if path == "insert.rs":
                    self.assertIn("·", rows[start + 1][:width // 2])
                    self.assertIn(long[1], rows[start + 1][width // 2:])
                else:
                    self.assertIn(long[1], rows[start + 1][:width // 2])
                    self.assertIn("·", rows[start + 1][width // 2:])
                last_row_idx = start + len(long) - 1
                self.assertRegex(rows[last_row_idx][:width // 2], rf"\b{len(old)}\s+{re.escape(old[-1])}")
                self.assertRegex(rows[last_row_idx][width // 2:], rf"\b{len(new)}\s+{re.escape(new[-1])}")

                # The old and new sides keep their own row and word tints after alignment.
                vt = self.auto_vt(diff_bid)
                deleted, added = "48;2;42;13;25", "48;2;7;36;29"
                self.assertEqual(self.vt_styles(vt, "- "), [{"1", "38;5;9", deleted}] * (len(old) - 2))
                self.assertEqual(self.vt_styles(vt, "+ "), [{"1", "38;5;10", added}] * (len(new) - 2))
                comment_bg = added if path == "insert.rs" else deleted
                self.assertEqual(self.vt_styles(vt, "//"), [{"3", comment_bg}] * 2)
                self.assertEqual(self.vt_styles(vt, "const"), [{"38;5;9", deleted}, {"38;5;9", added}])
                before, after = ("1200", "2400") if path == "insert.rs" else ("2400", "1200")
                self.assertEqual(self.vt_styles(vt, before), [{"38;5;13", "48;2;78;21;45"}])
                self.assertEqual(self.vt_styles(vt, after), [{"38;5;13", "48;2;13;69;54"}])
                self.assertEqual(self.vt_styles(vt, "fn"), [{"38;5;9"}] * 2)
                self.assertEqual(self.vt_styles(vt, "dispatch"), [{"38;5;12"}] * 2)

    def test_sbs_change_navigation_and_palette(self):
        path = self.main / "settings.lua"
        path.write_text('local n = 1200\n\t-- 设置\nreturn n\n')
        self.git("add", path)
        self.commit(self.main, "settings")
        path.write_text('local n = 2400\n\t-- 设置\nprint(n)\nreturn n\n')
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d["effective_layout"] == "sbs", size=(153, 24))
        # Default "auto" adapts TrueColor NIGHTWIRE <-> Daylight Cyber live on set_theme.
        self.assertEqual(self.diff_info(bid)["scheme"], "auto")
        dark_auto_vt = self.capture(bid, fmt="vt")
        self.assertIn("48;2;7;36;29", dark_auto_vt)
        self.assertIn("48;2;42;13;25", dark_auto_vt)
        self.set_diff_theme(bid, scheme="light")
        light_auto_vt = self.capture(bid, fmt="vt")
        self.assertIn("48;2;220;245;235", light_auto_vt)
        self.assertIn("48;2;253;230;239", light_auto_vt)
        self.set_diff_theme(bid, scheme="dark")
        # Cycle c: auto -> dark -> light -> ansi (terminal palette inheritance).
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: dark" in s)
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: light" in s)
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: ansi" in s)
        self.send_keys(bid, "b")
        initial = self.wait_capture(bid, lambda s: "1 / 2" in s)
        self.assertEqual(initial.count("-- 设置"), 2)
        self.assertNotIn("»", initial)
        self.assertEqual(self.diff_info(bid)["hunk_count"], 1)
        self.send_keys(bid, "]")
        self.wait_capture(bid, lambda s: "2 / 2" in s)
        self.assertEqual(self.diff_info(bid)["diff_cursor"], 3)
        # Terminal changes recolor the open block without a resize or refresh.
        self.set_diff_theme(bid, scheme="light", foreground="#110011", background="#ffff00",
                            palette=["1=#792133", "2=#111222"])
        auto = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(auto, " n = "), [{"48;2;253;230;239"}, {"48;2;220;245;235"}])
        self.assertEqual(self.vt_styles(auto, "1200"), [{"38;5;5", "48;2;250;204;224"}])
        self.assertEqual(self.vt_styles(auto, "2400"), [{"38;5;5", "48;2;186;235;216"}])
        self.assertEqual(self.vt_styles(auto, "print"), [{"38;5;4", "48;2;203;239;224"}])
        self.assertEqual(self.vt_styles(auto, "return"), [{"38;5;1"}] * 2)
        self.assertEqual(self.vt_styles(auto, "-- 设置"), [{"3"}] * 2)
        for token, index in (("- ", 1), ("+ ", 2), ("-1", 1), ("+2", 2)):
            self.assert_ansi_fg(auto, token, index)

        # Same scheme, different palette. The live screen must still reference
        # the two slots whose RGB values Rex changed, even on cached rows.
        self.set_diff_theme(bid, scheme="light", foreground="#110011", background="#ffff00",
                            palette=["1=#a12435", "2=#075431"])
        opts = json.dumps({"format": "vt", "extra_palette": True, "trim": True})
        screen = json.loads(self.rex("block", "call", "-s", self.sid, "-b", bid,
                                     "format", opts, raw=True))["content"]
        for sign, index, rgb in (("- ", 1, "a1/24/35"), ("+ ", 2, "07/54/31")):
            self.assertIn(f"\x1b]4;{index};rgb:{rgb}", screen)
            self.assert_ansi_fg(screen, sign, index)

        # c cycles ansi -> auto -> dark -> light -> ansi without moving the change cursor.
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: auto" in s)
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: dark" in s)
        dark_forced = self.capture(bid, fmt="vt")
        self.assertIn("48;2;7;36;29", dark_forced)
        self.assertIn("48;2;42;13;25", dark_forced)
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: light" in s)
        self.set_diff_theme(bid, scheme="dark")
        light = self.capture(bid, fmt="vt")
        self.assertIn("48;2;220;245;235", light)
        self.assertIn("48;2;253;230;239", light)
        self.send_keys(bid, "c")
        self.wait_capture(bid, lambda s: "Theme: ansi" in s)
        restored = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(restored, " n = "), [{"48;2;42;13;25"}, {"48;2;7;36;29"}])
        self.assert_ansi_fg(restored, "- ", 9)
        self.assert_ansi_fg(restored, "+ ", 10)
        self.assertEqual(self.diff_info(bid)["diff_cursor"], 3)
        self.send_keys(bid, "[")
        self.wait_capture(bid, lambda s: "1 / 2" in s)
        # Cursor tints apply to both sides except the edited words.
        cursor = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(cursor, " n = "), [{"48;2;59;19;35"}, {"48;2;11;51;41"}])
        self.assertEqual(self.vt_styles(cursor, "- "), [{"1", "38;5;9", "48;2;59;19;35"}])
        self.assertEqual(self.vt_styles(cursor, "+ "), [{"1", "38;5;10", "48;2;11;51;41"},
                                                   {"1", "38;5;10", "48;2;7;36;29"}])
        # Both active markers must stand out from the next green edge.
        self.assertEqual(["7" in style for style in self.vt_styles(cursor, "▎")], [True, True, False])
        self.assertEqual(self.vt_styles(cursor, "1200"), [{"38;5;13", "48;2;78;21;45"}])
        self.assertEqual(self.vt_styles(cursor, "2400"), [{"38;5;13", "48;2;13;69;54"}])
        self.send_keys(bid, "]")
        self.wait_capture(bid, lambda s: "2 / 2" in s)
        self.send_keys(bid, "v", "v")
        self.wait_info(bid, lambda d: d["effective_layout"] == "unified", render=False)
        unified = self.capture(bid)
        self.assertIn("local n = 1200", unified)
        self.assertIn("local n = 2400", unified)
        self.assertIn("print(n)", unified)
        self.assertNotIn("»", unified)

    def test_sbs_paired_conflict_markers_and_rail(self):
        path = self.main / "markers.txt"
        path.write_text("before\nplain old line\nmore old text\n>>>>>>> old\n")
        self.git("add", path)
        self.commit(self.main, "before")
        path.write_text("<<<<<<< HEAD\nplain new line\nmore new text\nafter\n")
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d["effective_layout"] == "sbs", size=(162, 20))
        self.rex("block", "call", "-s", self.sid, "-b", bid, "set_scheme", json.dumps({"scheme": "ansi"}), raw=True)
        self.wait_info(bid, lambda d: d.get("scheme") == "ansi", render=False)
        self.wait_capture(bid, lambda screen: "HEAD" in screen)
        vt = self.auto_vt(bid)
        for marker in ("<<<<<<< HEAD", ">>>>>>> old"):
            self.assertEqual(self.vt_styles(vt, marker), [{"38;5;11", "48;2;43;29;8"}])
        # Only the marker side gets amber. The opposite side remains a normal edit.
        self.assertEqual(self.vt_styles(vt, "before"), [{"48;2;78;21;45"}])
        self.assertEqual(self.vt_styles(vt, "after"), [{"48;2;13;69;54"}])
        amber, blue = {"38;5;11"}, {"38;5;12"}
        self.assertEqual(self.vt_styles(vt, "█"), [amber, blue, blue, amber])
        # The last rail cell now contains an ordinary change and a marker.
        self.diff_resize(bid, 162, 6)
        self.assertEqual(self.vt_styles(self.auto_vt(bid), "█"), [amber, blue, amber])

    def test_sbs_expanded_gutter_width_and_binary_notice(self):
        path = self.main / "lines.lua"
        tail = "".join(f"-- row {i}\n" for i in range(2, 1004))
        path.write_text("local value = 0\n" + tail)
        self.git("add", "lines.lua")
        self.commit(self.main, "long tail")
        path.write_text("local value = 1\n" + tail)
        (self.main / "image.dat").write_bytes(b"\x00\x01")
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d["effective_layout"] == "sbs", size=(140, 18))
        self.send_keys(bid, "b", "z", "shift+g")
        screen = self.wait_capture(bid, lambda s: "-- row 1003" in s)
        last = next(row for row in screen.splitlines() if "-- row 1003" in row)
        self.assertRegex(last, r"1003\s+-- row 1003.*│.*1003\s+-- row 1003")
        self.send_keys(bid, "n")
        binary = self.wait_capture(bid, lambda s: "binary file" in s)
        self.assertEqual(binary.count("binary file"), 1)

    def test_sbs_navigation_past_large_insertion_to_fold(self):
        path = self.main / "items.lua"
        lines = [f"local item_{i} = {i}\n" for i in range(1, 11)]
        path.write_text("".join(lines))
        self.git("add", path)
        self.commit(self.main, "seed items")
        inserted = [f"-- inserted {i}\n" for i in range(1, 49)]
        path.write_text("".join(lines[:1] + inserted + lines[1:]))

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("effective_layout") == "sbs", size=(164, 20))
        self.send_keys(diff_bid, "b", "shift+g")
        self.wait_info(diff_bid, lambda d: d["diff_cursor"] == d["view_row_count"], render=False)
        screen = self.wait_capture(diff_bid, lambda s: "inserted 48" in s and "unchanged lines" in s)
        # Aligned SBS shows spacer dots opposite the insertion and keeps the trailing fold aligned.
        self.assertIn("·", screen)
        self.assertEqual(screen.count("item_2 = 2"), 2)
        self.send_keys(diff_bid, "enter", "shift+g")
        self.wait_info(diff_bid, lambda d: d["expanded_fold_count"] == 1, render=False)
        expanded = self.wait_capture(diff_bid, lambda s: s.count("item_10 = 10") == 2)
        self.assertNotIn("unchanged lines", expanded)
        self.send_keys(diff_bid, "g")
        self.wait_capture(diff_bid, lambda s: s.count("item_1 = 1") == 2 and "inserted 1" in s)

    def test_layout_toggle_and_auto_fallback(self):
        (self.main / "tracked").write_text("fixture\nnew line here\n")
        diff_bid = self.open_diff()["block_ids"][0]
        # 80 cols -> auto-collapsed sidebar, full-width unified (< 106 diff cols).
        narrow = self.wait_info(diff_bid, lambda d: d.get("last_width") == 80, size=(80, 24))
        self.assertEqual(narrow["layout_pref"], "auto")
        self.assertEqual(narrow["last_right_w"], 80)
        self.assertLess(narrow["last_right_w"], 106)
        self.assertEqual(narrow["effective_layout"], "unified")

        # Wide pane (164 cols) -> right_w >= 106 -> auto switches to side-by-side.
        self.diff_resize(diff_bid, 164, 32)
        wide = self.wait_info(diff_bid, lambda d: d.get("last_width") == 164, render=False)
        self.assertGreaterEqual(wide["last_right_w"], 106)
        self.assertEqual(wide["effective_layout"], "sbs")
        wide_screen = self.wait_capture(diff_bid, lambda s: "auto·sbs" in s)
        self.assertIn("│", wide_screen)

        # Back to 80 cols -> auto falls back to unified again.
        self.diff_resize(diff_bid, 80, 24)
        narrow2 = self.wait_info(diff_bid, lambda d: d.get("last_width") == 80 and d.get("effective_layout") == "unified", render=False)
        self.assertEqual(narrow2["effective_layout"], "unified")

        # Cycle manual layout overrides: auto -> sbs -> unified -> auto.
        self.send_keys(diff_bid, "v")
        sbs = self.wait_info(diff_bid, lambda d: d.get("layout_pref") == "sbs" and d.get("effective_layout") == "sbs", render=False)
        self.assertEqual(sbs["effective_layout"], "sbs")
        sbs_screen = self.wait_capture(diff_bid, lambda s: "sbs" in s)
        self.assertIn("│", sbs_screen)

        self.send_keys(diff_bid, "v")
        uni = self.wait_info(diff_bid, lambda d: d.get("layout_pref") == "unified" and d.get("effective_layout") == "unified", render=False)
        self.assertEqual(uni["effective_layout"], "unified")

        self.send_keys(diff_bid, "v")
        auto_back = self.wait_info(diff_bid, lambda d: d.get("layout_pref") == "auto" and d.get("effective_layout") == "unified", render=False)
        self.assertEqual(auto_back["layout_pref"], "auto")

    def test_close_reopen_and_config_reload(self):
        (self.main / "tracked").write_text("fixture\nreload test\n")
        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 1)

        # Close via q key (send press only; release can race self:close() and hit 404).
        self.rex("block", "send-key", "-s", self.sid, "-b", diff_bid, "--action", "press", "q", raw=True)

        def closed():
            snap = self.snapshot()
            ids = [b["block_id"] for w in snap["windows"] for layer in w.get("layers", []) for b in layer.get("blocks", [])]
            return diff_bid not in ids
        self.wait(closed)

        # Reopen cleanly.
        reopened = self.open_diff()
        self.assertFalse(reopened.get("reused"))
        new_bid = reopened["block_ids"][0]
        self.assertNotEqual(new_bid, diff_bid)
        self.wait_info(new_bid, lambda d: d.get("file_count") == 1)

        # Config reload succeeds cleanly with zero diagnostics.
        reloaded = self.rex("config", "reload")
        self.assertFalse(reloaded.get("diagnostics"), reloaded)
        self.wait_for_diff_plugin()
        after = self.diff_refresh(new_bid)
        self.assertIsNone(after.get("error"))
        self.log.flush()
        self.log.seek(0)
        log_text = self.log.read()
        self.assertNotIn("field \"output\" is not supported", log_text)

    def test_merge_conflict_grouping(self):
        (self.main / "conflict.txt").write_text("base\nend\n")
        self.git("add", "conflict.txt", cwd=self.main)
        self.commit(self.main, "base")
        self.git("checkout", "-q", "-b", "side", cwd=self.main)
        (self.main / "conflict.txt").write_text("side version\nend\n")
        self.git("add", "conflict.txt", cwd=self.main)
        self.commit(self.main, "side")
        self.git("checkout", "-q", "main", cwd=self.main)
        (self.main / "conflict.txt").write_text("main version\nend\n")
        self.git("add", "conflict.txt", cwd=self.main)
        self.commit(self.main, "main")
        merge = subprocess.run(
            ["git", "-C", self.main, "-c", "user.name=Test", "-c", "user.email=test@example.org", "merge", "side"],
            capture_output=True, env=self.env, text=True,
        )
        self.assertNotEqual(merge.returncode, 0)
        status = self.git("status", "--porcelain=v2", cwd=self.main)
        self.assertTrue(
            any(line.startswith("u ") and line.endswith("\tconflict.txt") or line.startswith("u ") and " conflict.txt" in line for line in status.splitlines()),
            f"Expected real unmerged entry in porcelain=v2 status:\n{status}",
        )

        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("file_count") >= 1 and d.get("last_width", 0) > 0)
        self.assertEqual(info["selected_path"], "conflict.txt")
        self.assertIsNone(info.get("error"))
        screen = self.wait_capture(diff_bid, lambda s: "Conflicts" in s and "Ours" in s)
        self.assertIn("Conflicts", screen)
        self.assertIn("conflict.txt", screen)
        self.assertIn("Ours", screen)
        self.assertIn("main version", screen)
        self.assertIn("side version", screen)
        # In unified mode, shared line 2 `end` must carry old line number 2 (not shifted to 1).
        end_lines = [line for line in screen.splitlines() if line.rstrip("│█▐ ").endswith("end")]
        self.assertTrue(end_lines, f"Missing shared 'end' line:\n{screen}")
        self.assertRegex(end_lines[0], r"│\s*2│\s*\d+\s+end", msg=f"Bad line number for 'end':\n{screen}")
        # Verify sidebar stats match rendered conflict diff (+4 -0 for the 4 conflict-marker/theirs lines).
        self.assertRegex(screen, r"\+4\b", msg=f"Expected matching conflict add stat:\n{screen}")

    def test_rename_rename_conflict_au_ua_dd(self):
        self.git("checkout", "-q", "-b", "side", cwd=self.main)
        self.git("mv", "tracked", "b-theirs", cwd=self.main)
        self.commit(self.main, "rename to b-theirs")
        self.git("checkout", "-q", "main", cwd=self.main)
        self.git("mv", "tracked", "a-ours", cwd=self.main)
        self.commit(self.main, "rename to a-ours")
        merge = subprocess.run(
            ["git", "-C", self.main, "-c", "user.name=Test", "-c", "user.email=test@example.org", "merge", "side"],
            capture_output=True, env=self.env, text=True,
        )
        self.assertNotEqual(merge.returncode, 0)
        short = self.git("status", "--short", cwd=self.main)
        self.assertIn("AU a-ours", short)
        self.assertIn("UA b-theirs", short)
        self.assertIn("DD tracked", short)

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 3 and d.get("last_width", 0) > 0)

        self.select_file(diff_bid, "a-ours")
        ours_screen = self.wait_capture(diff_bid, lambda s: "a-ours" in s and "Ours" in s)
        self.assertIn("Ours", ours_screen)
        self.assertNotIn("Theirs", ours_screen)

        self.select_file(diff_bid, "b-theirs")
        theirs_screen = self.wait_capture(diff_bid, lambda s: "b-theirs" in s and "Theirs" in s)
        self.assertIn("Theirs", theirs_screen)

        self.select_file(diff_bid, "tracked")
        dd_screen = self.wait_capture(diff_bid, lambda s: "deleted" in s.lower() or "both" in s.lower())
        self.assertIn("deleted", dd_screen.lower())
        self.assertIn("both", dd_screen.lower())

    def test_many_untracked_files_perf(self):
        many = self.main / "untracked_many"
        many.mkdir()
        for i in range(1750):
            (many / f"u_{i:04d}.txt").write_text(f"line {i}\n")

        t0 = time.monotonic()
        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("file_count") == 1750 and d.get("last_width", 0) > 0, timeout=15)
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        self.assertIsNone(info.get("error"))
        self.assertGreaterEqual(info["refresh_count"], 1)
        screen = self.capture(diff_bid)
        self.assertNotIn("deadline exceeded", screen.lower())
        self.assertNotIn("watchdog", screen.lower())
        print(f"\n[perf] open_1750_untracked_single_dir={elapsed_ms:.1f}ms", flush=True)

    def test_file_list_truncation_2001_files(self):
        many = self.main / "untracked_2001"
        many.mkdir()
        for i in range(2001):
            (many / f"u_{i:04d}.txt").write_text(f"line {i}\n")
        porcelain_lines = [ln for ln in self.git("status", "--porcelain", "--untracked-files=all", cwd=self.main).splitlines() if ln]
        self.assertEqual(len(porcelain_lines), 2001)

        t0 = time.monotonic()
        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(
            diff_bid,
            lambda d: d.get("file_count") == 2000 and d.get("last_width", 0) > 0,
            timeout=15,
        )
        elapsed_ms = (time.monotonic() - t0) * 1000.0
        self.assertIsNone(info.get("error"))
        self.assertIs(info.get("list_truncated"), True)
        self.assertIs(info.get("diff_truncated"), False)
        self.assertIs(info.get("truncated"), True)
        grp_screen = self.wait_capture(diff_bid, lambda s: "truncat" in s.lower() and "2000" in s)
        self.assertIn("2000", grp_screen)

        # Esc must not dismiss the persistent truncation indicator.
        self.send_keys(diff_bid, "esc")
        time.sleep(0.05)
        after_esc = self.diff_info(diff_bid)
        self.assertIs(after_esc.get("list_truncated"), True)
        esc_screen = self.capture(diff_bid)
        self.assertIn("truncat", esc_screen.lower())
        self.assertIn("2000", esc_screen)

        # Combined mode keeps the notice; hiding the sidebar keeps the header indicator.
        self.send_keys(diff_bid, "m")
        comb = self.wait_info(diff_bid, lambda d: d.get("scope") == "combined", render=False)
        self.assertEqual(comb["file_count"], 2000)
        self.assertIs(comb.get("list_truncated"), True)
        self.assertIs(comb.get("diff_truncated"), False)
        self.assertIs(comb.get("truncated"), True)
        comb_screen = self.wait_capture(diff_bid, lambda s: "truncat" in s.lower() and "2000" in s)
        self.assertIn("2000", comb_screen)

        self.send_keys(diff_bid, "b")
        self.wait_info(diff_bid, lambda d: d.get("show_sidebar") is False, render=False)
        hidden_screen = self.capture(diff_bid)
        first_line = hidden_screen.splitlines()[0].lower()
        self.assertIn("truncat", first_line, f"Header missing truncation tag with sidebar hidden:\n{hidden_screen}")
        self.assertIn("2000", first_line)

        # Resize narrow (50x19): header must remain non-blank and show truncation badge.
        self.send_keys(diff_bid, "b")
        self.wait_info(diff_bid, lambda d: d.get("show_sidebar") is True, render=False)
        self.send_keys(diff_bid, "m")
        self.wait_info(diff_bid, lambda d: d.get("scope") == "grouped", render=False)
        self.diff_resize(diff_bid, 50, 19)
        self.wait_info(diff_bid, lambda d: d.get("last_width") == 50 and d.get("last_height") == 19, render=False)
        for key in (None, "j", "m", "esc", "r"):
            if key == "r":
                prev_ref = self.diff_info(diff_bid)["refresh_count"]
                self.send_keys(diff_bid, key)
                self.wait_info(diff_bid, lambda d: d.get("refresh_count", 0) > prev_ref, render=False, timeout=15)
            elif key is not None:
                self.send_keys(diff_bid, key)
                time.sleep(0.05)
            narrow_hdr = self.capture(diff_bid).splitlines()[0]
            self.assertTrue(narrow_hdr.strip(), f"Header blank at 50x19 after key={key!r}")
            self.assertIn("2000+", narrow_hdr, f"Missing truncation badge at 50x19 after key={key!r}: {narrow_hdr!r}")
            self.assertIs(self.diff_info(diff_bid).get("list_truncated"), True)

        # Trim below cap (1,999 files) and refresh at 50x19 -> truncation clears cleanly.
        (many / "u_2000.txt").unlink()
        (many / "u_1999.txt").unlink()
        before_ref = self.diff_info(diff_bid)["refresh_count"]
        self.send_keys(diff_bid, "r")
        cleared = self.wait_info(
            diff_bid,
            lambda d: d.get("refresh_count", 0) > before_ref and d.get("file_count") == 1999,
            render=False,
            timeout=15,
        )
        self.assertIs(cleared.get("list_truncated"), False)
        self.assertIs(cleared.get("diff_truncated"), False)
        self.assertIs(cleared.get("truncated"), False)
        cleared_narrow = self.capture(diff_bid)
        self.assertNotIn("2000+", cleared_narrow.splitlines()[0], f"Stale narrow truncation badge:\n{cleared_narrow}")
        self.assertNotIn("truncat", cleared_narrow.lower(), f"Stale truncation notice:\n{cleared_narrow}")

        # Verify wide view (120x32) with sidebar visible also has no stale truncation banner.
        self.diff_resize(diff_bid, 120, 32)
        self.wait_info(diff_bid, lambda d: d.get("last_width") == 120, render=False)
        cleared_screen = self.capture(diff_bid)
        self.assertNotIn("truncat", cleared_screen.lower(), f"Stale truncation notice:\n{cleared_screen}")
        print(f"\n[perf] open_2001_untracked_truncated={elapsed_ms:.1f}ms", flush=True)

    def test_symlinks_never_followed(self):
        ext_sentinel = "REXUE_OUTSIDE_SECRET_9f8e7d"
        outside = self.home / "outside_secret.txt"
        outside.write_text("\n".join(f"{ext_sentinel}_{i}" for i in range(7)) + "\n")
        (self.main / "ext_link").symlink_to(outside)

        inrepo_sentinel = "REXUE_INREPO_TARGET_4a5b6c"
        (self.main / "tracked").write_text(inrepo_sentinel + "\n")
        self.git("add", "tracked", cwd=self.main)
        self.commit(self.main, "tracked sentinel")
        (self.main / "int_link").symlink_to("tracked")

        (self.main / "link_broken").symlink_to(self.home / "does_not_exist_target")

        (self.main / "link_tracked").symlink_to("tracked")
        self.git("add", "link_tracked", cwd=self.main)
        self.commit(self.main, "add tracked symlink")
        (self.main / "link_tracked").unlink()
        (self.main / "link_tracked").symlink_to(outside)

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 4 and d.get("last_width", 0) > 0)

        # Neither Grouped nor Combined may display +7 stats for ext_link or +1 for int_link.
        for scope in ("grouped", "combined"):
            if scope == "combined":
                self.send_keys(diff_bid, "m")
                self.wait_info(diff_bid, lambda d: d.get("scope") == "combined", render=False)
            screen = self.capture(diff_bid)
            ext_rows = [line for line in screen.splitlines() if "ext_link" in line and ("??" in line or "A " in line)]
            self.assertTrue(ext_rows, f"Missing ext_link row in {scope}:\n{screen}")
            self.assertNotIn("+7", ext_rows[0], f"ext_link leaked target stats in {scope}:\n{ext_rows[0]}")
            int_rows = [line for line in screen.splitlines() if "int_link" in line and ("??" in line or "A " in line)]
            self.assertTrue(int_rows, f"Missing int_link row in {scope}:\n{screen}")
            self.assertNotIn("+1", int_rows[0], f"int_link leaked target stats in {scope}:\n{int_rows[0]}")

        # Return to grouped, grow external target to 11 lines, refresh -> still no +11 stat.
        self.send_keys(diff_bid, "m")
        self.wait_info(diff_bid, lambda d: d.get("scope") == "grouped", render=False)
        outside.write_text("\n".join(f"{ext_sentinel}_{i}" for i in range(11)) + "\n")
        before_ref = self.diff_info(diff_bid)["refresh_count"]
        self.send_keys(diff_bid, "r")
        self.wait_info(diff_bid, lambda d: d.get("refresh_count", 0) > before_ref, render=False)
        ref_screen = self.capture(diff_bid)
        ext_rows = [line for line in ref_screen.splitlines() if "ext_link" in line and "??" in line]
        self.assertTrue(ext_rows, ref_screen)
        self.assertNotIn("+11", ext_rows[0], f"ext_link leaked updated target stats:\n{ext_rows[0]}")

        # Inspect every symlink preview (including pressing z to expand folds).
        for name in ("ext_link", "int_link", "link_broken", "link_tracked"):
            self.select_file(diff_bid, name)
            self.send_keys(diff_bid, "z")
            time.sleep(0.05)
            screen = self.capture(diff_bid)
            self.assertNotIn(ext_sentinel, screen, f"External secret leaked via {name}:\n{screen}")
            if name == "int_link":
                self.assertNotIn(inrepo_sentinel, screen, f"In-repo target leaked via int_link:\n{screen}")
                self.assertIn("symlink", screen.lower(), f"Expected symlink notice for int_link:\n{screen}")
            elif name == "ext_link":
                self.assertIn("symlink", screen.lower(), f"Expected symlink notice for ext_link:\n{screen}")
            elif name == "link_broken":
                self.assertIn("symlink", screen.lower(), f"Expected symlink notice for link_broken:\n{screen}")
                self.assertIn("broken", screen.lower(), f"Expected broken symlink notice:\n{screen}")
            else:
                # Tracked symlink diff shows literal link target path change, never target file contents.
                self.assertIn("outside_secret.txt", screen, f"Expected tracked symlink target path:\n{screen}")

    def test_literal_pathspecs_and_colon_filename(self):
        (self.main / "a[1].txt").write_text("bracket-old\n")
        (self.main / "a1.txt").write_text("plain-old\n")
        (self.main / "foo:bar.txt").write_text("colon-old\n")
        self.git("add", "a[1].txt", "a1.txt", "foo:bar.txt", cwd=self.main)
        self.commit(self.main, "pathspec files")

        (self.main / "a[1].txt").write_text("bracket-new\n")
        (self.main / "a1.txt").write_text("plain-new\n")
        (self.main / "foo:bar.txt").write_text("colon-new\n")

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 3 and d.get("last_width", 0) > 0)

        self.select_file(diff_bid, "a[1].txt")
        bracket_screen = self.wait_capture(diff_bid, lambda s: "bracket-new" in s)
        self.assertIn("bracket-old", bracket_screen)
        self.assertNotIn("plain-old", bracket_screen)
        self.assertNotIn("plain-new", bracket_screen)

        self.select_file(diff_bid, "foo:bar.txt")
        colon_screen = self.wait_capture(diff_bid, lambda s: "colon-new" in s)
        self.assertIn("colon-old", colon_screen)

    def test_head_filename_and_removed_repo_error(self):
        (self.main / "HEAD").write_text("root HEAD file old\n")
        self.git("add", "HEAD", cwd=self.main)
        self.commit(self.main, "add root HEAD file")
        (self.main / "HEAD").write_text("root HEAD file new\n")
        (self.main / "tracked").write_text("fixture\nalso changed\n")

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("file_count") == 2 and d.get("last_width", 0) > 0)

        # Combined mode must disambiguate HEAD revision from root file named HEAD.
        self.send_keys(diff_bid, "m")
        comb = self.wait_info(diff_bid, lambda d: d.get("scope") == "combined", render=False)
        self.assertIsNone(comb.get("error"))
        self.assertEqual(comb["file_count"], 2)

        # Verify Esc clears transient status_msg when healthy.
        self.send_keys(diff_bid, "r")
        self.wait_capture(diff_bid, lambda s: "Refreshed" in s)
        self.send_keys(diff_bid, "esc")
        self.wait_capture(diff_bid, lambda s: "Refreshed" not in s)

        # Remove/move the repo directory and refresh -> explicit error, not "Working tree is clean".
        moved = self.home / "projects/app-gone"
        self.main.rename(moved)
        self.send_keys(diff_bid, "r")
        err_info = self.wait_info(diff_bid, lambda d: bool(d.get("error")), render=False)
        self.assertTrue(err_info["error"])
        err_screen = self.wait_capture(diff_bid, lambda s: "Working tree is clean" not in s)
        self.assertNotIn("Working tree is clean", err_screen)
        self.assertNotIn("No changes", err_screen)

        # Pressing Esc while repo_data is nil must preserve the load error (not revert to "clean").
        self.send_keys(diff_bid, "esc")
        time.sleep(0.05)
        after_esc = self.diff_info(diff_bid)
        self.assertTrue(after_esc.get("error"), f"Expected error to persist after Esc: {after_esc}")
        after_esc_screen = self.capture(diff_bid)
        self.assertNotIn("Working tree is clean", after_esc_screen)
        self.assertNotIn("No changes", after_esc_screen)

    def test_selection_header_body_consistency_on_tree_toggle(self):
        (self.main / "a").write_text("staged a\n")
        self.git("add", "a", cwd=self.main)
        (self.main / "b").write_text("unstaged b\n")

        diff_bid = self.open_diff()["block_ids"][0]
        start = self.wait_info(diff_bid, lambda d: d.get("file_count") == 2 and d.get("last_width", 0) > 0)
        self.assertEqual(start["selected_path"], "a")

        # k -> Staged Changes group header, left -> collapse it, t -> toggle flat mode.
        self.send_keys(diff_bid, "k")
        time.sleep(0.05)
        self.send_keys(diff_bid, "left")
        time.sleep(0.05)
        self.send_keys(diff_bid, "t")
        after = self.wait_info(diff_bid, lambda d: d.get("flat") is True, render=False)
        screen = self.capture(diff_bid)
        sel_path = after["selected_path"]
        sel_key = after["selected_key"]
        self.assertTrue(sel_path and sel_key and sel_key.endswith(":" + sel_path), f"Desynced info: {after}")
        first_line = screen.splitlines()[0]
        self.assertIn(sel_path, first_line, f"Header does not match selected_path={sel_path}:\n{screen}")
        # Verify diff body corresponds to the selected file.
        if sel_path == "a":
            self.assertIn("staged a", screen)
        else:
            self.assertIn("unstaged b", screen)

    def test_no_newline_at_eof_indicator(self):
        (self.main / "eof.txt").write_text("hello\n")
        self.git("add", "eof.txt", cwd=self.main)
        self.commit(self.main, "with trailing newline")
        (self.main / "eof.txt").write_text("hello")  # remove trailing newline only

        diff_bid = self.open_diff()["block_ids"][0]
        self.wait_info(diff_bid, lambda d: d.get("selected_path") == "eof.txt" and d.get("last_width", 0) > 0)
        uni_screen = self.wait_capture(diff_bid, lambda s: "No newline at end of file" in s)
        self.assertIn("No newline at end of file", uni_screen)

        # Verify in side-by-side mode too (right side shows the indicator).
        self.diff_resize(diff_bid, 164, 32)
        self.wait_info(diff_bid, lambda d: d.get("effective_layout") == "sbs", render=False)
        sbs_screen = self.wait_capture(diff_bid, lambda s: "auto·sbs" in s and "No newline at end of file" in s)
        meta_lines = [line for line in sbs_screen.splitlines() if "No newline at end of file" in line]
        self.assertTrue(meta_lines, sbs_screen)
        self.assertIn("│", meta_lines[0])
        left_part, right_part = meta_lines[0].split("│", 1)
        self.assertNotIn("No newline at end of file", left_part)
        self.assertIn("No newline at end of file", right_part)

    def test_staged_folds_and_word_diff_highlight(self):
        lines = [f"local item_{i} = {i}" for i in range(1, 22)]
        lines[8] = 'local greeting = "hello world"'
        (self.main / "staged_folds.lua").write_text("\n".join(lines) + "\n")
        self.git("add", "staged_folds.lua", cwd=self.main)
        self.commit(self.main, "seed 21 lines")

        changed = list(lines)
        changed[8] = 'local greeting = "hello rexue"'
        (self.main / "staged_folds.lua").write_text("\n".join(changed) + "\n")
        self.git("add", "staged_folds.lua", cwd=self.main)

        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("selected_path") == "staged_folds.lua" and d.get("last_width", 0) > 0)
        self.assertEqual(info["effective_layout"], "unified")

        screen = self.wait_capture(diff_bid, lambda s: "6 unchanged lines" in s and "10 unchanged lines" in s)
        self.assertIn("6 unchanged lines", screen)
        self.assertIn("10 unchanged lines", screen)

        # Word tints override the row background without changing string syntax.
        self.rex("block", "call", "-s", self.sid, "-b", diff_bid, "set_scheme", json.dumps({"scheme": "ansi"}), raw=True)
        self.wait_info(diff_bid, lambda d: d.get("scheme") == "ansi", render=False)
        vt = self.auto_vt(diff_bid)
        self.assertEqual(self.vt_styles(vt, '"hello '),
                         [{"38;5;10", "48;2;42;13;25"}, {"38;5;10", "48;2;7;36;29"}])
        self.assertEqual(self.vt_styles(vt, "world"), [{"38;5;10", "48;2;78;21;45"}])
        self.assertEqual(self.vt_styles(vt, "rexue"), [{"38;5;10", "48;2;13;69;54"}])

        # Move past the leading fold and two context rows to the deletion, then the addition.
        self.send_keys(diff_bid, "tab", "j", "j", "j")
        self.wait_info(diff_bid, lambda d: d.get("focus") == "diff" and d["diff_cursor"] == 4, render=False)
        cursor = self.auto_vt(diff_bid)
        self.assertEqual(self.vt_styles(cursor, '"hello ')[0], {"38;5;10", "48;2;59;19;35"})
        self.assertEqual(self.vt_styles(cursor, "- "), [{"1", "38;5;9", "48;2;59;19;35"}])
        self.assertIn({"2", "48;2;59;19;35"}, self.vt_styles(cursor, "│"))
        self.assertEqual(self.vt_styles(cursor, "world"), [{"38;5;10", "48;2;78;21;45"}])
        self.send_keys(diff_bid, "j")
        self.wait_info(diff_bid, lambda d: d["diff_cursor"] == 5, render=False)
        self.set_diff_theme(diff_bid, scheme="light")
        cursor = self.auto_vt(diff_bid)
        self.assertEqual(self.vt_styles(cursor, '"hello ')[1], {"38;5;2", "48;2;203;239;224"})
        self.assertEqual(self.vt_styles(cursor, "rexue"), [{"38;5;2", "48;2;186;235;216"}])

        # Expand all folds -> both leading and trailing folds expand (22 rows in unified, 21 in SBS).
        self.send_keys(diff_bid, "z")
        expanded = self.wait_info(diff_bid, lambda d: d.get("expanded_fold_count") == 2, render=False)
        self.assertEqual(expanded["view_row_count"], 22)
        exp_screen = self.wait_capture(diff_bid, lambda s: "item_1 = 1" in s and "item_21 = 21" in s)
        self.assertIn("item_1 = 1", exp_screen)
        self.assertIn("item_21 = 21", exp_screen)

        # Switch to SBS -> 21 aligned rows.
        self.diff_resize(diff_bid, 164, 32)
        sbs = self.wait_info(diff_bid, lambda d: d.get("effective_layout") == "sbs", render=False)
        self.assertEqual(sbs["view_row_count"], 21)

    def test_narrow_stacked_file_list_and_diff(self):
        (self.main / "a.txt").write_text("old a\n")
        (self.main / "b.txt").write_text("old b\n")
        self.git("add", "a.txt", "b.txt", cwd=self.main)
        self.commit(self.main, "two files")
        (self.main / "a.txt").write_text("new a\n")
        (self.main / "b.txt").write_text("new b\n")

        bid = self.open_diff()["block_ids"][0]
        wide = self.wait_info(bid, lambda d: d.get("file_count") == 2 and d.get("last_width") == 120)

        # Right on an already-expanded group must leave it expanded.
        self.send_keys(bid, "g", "right")
        self.assertEqual(self.diff_info(bid)["tree_row_count"], wide["tree_row_count"])

        def cell(screen, text):
            return next((y, line.index(text)) for y, line in enumerate(screen.splitlines()) if text in line)

        def stacked(selected, other):
            # The unselected filename can only appear in the list, not in the headers.
            old, new = f"- old {selected}", f"+ new {selected}"
            name = f"{other}.txt"
            screen = self.wait_capture(bid, lambda s: name in s and old in s and new in s)
            self.assertLess(cell(screen, name)[0], cell(screen, old)[0], screen)
            return screen

        narrow = self.wait_info(bid, lambda d: d["last_width"] == 55, size=(55, 24))
        self.assertEqual((narrow["last_right_w"], narrow["focus"]), (55, "files"))
        stacked("a", "b")
        self.send_keys(bid, "left")
        self.wait_info(bid, lambda d: d["tree_row_count"] == 1, render=False)
        self.send_keys(bid, "right", "j", "j")
        stacked("b", "a")
        self.send_keys(bid, "tab")
        self.wait_info(bid, lambda d: d["focus"] == "diff", render=False)
        visible = stacked("b", "a")
        self.send_keys(bid, "tab")
        self.wait_info(bid, lambda d: d["focus"] == "files", render=False)

        self.send_keys(bid, "b")
        hidden = self.wait_capture(bid, lambda s: "a.txt" not in s and "+ new b" in s)
        self.assertEqual(cell(visible, "+ new b")[1], cell(hidden, "+ new b")[1])
        self.assertEqual(self.diff_info(bid)["focus"], "diff")
        self.send_keys(bid, "b")
        stacked("b", "a")
        self.send_keys(bid, "/", "a")
        self.wait_capture(bid, lambda s: "/ a" in s and "b.txt" not in s and "+ new a" in s)
        self.send_keys(bid, "enter", "esc")
        screen = stacked("a", "b")

        def mouse(screen, text, **payload):
            y, x = cell(screen, text)
            event = {"type": "mouse", "payload": {"x": x, "y": y, **payload}}
            self.rex("api", "call", "-s", self.sid, "block.event",
                     json.dumps({"block_id": bid, "event": event}), raw=True)

        # Rex API 69 delivers motion to Lua blocks while a button is down.
        mouse(screen, "b.txt", action="motion", buttons={"left": True})
        screen = stacked("b", "a")
        self.assertEqual(self.diff_info(bid)["focus"], "diff")
        mouse(screen, "a.txt", action="press", button="left")
        screen = stacked("a", "b")
        self.assertEqual(self.diff_info(bid)["focus"], "files")
        mouse(screen, "+ new a", action="press", button="left")
        self.wait_info(bid, lambda d: d["focus"] == "diff" and d["diff_cursor"] == d["view_row_count"], render=False)
        stacked("a", "b")

        for width in (56, 68, 79):
            with self.subTest(width=width):
                narrow = self.wait_info(bid, lambda d: d["last_width"] == width, size=(width, 24))
                self.assertEqual(narrow["last_right_w"], width)
                stacked("a", "b")

        # 80..103 auto-collapses the sidebar to full-width unified diff; `b` opens it on demand.
        for width in (80, 103):
            with self.subTest(width=width):
                mid = self.wait_info(bid, lambda d: d["last_width"] == width, size=(width, 24))
                self.assertEqual(mid["last_right_w"], width)
                self.wait_capture(bid, lambda s: "[b 2 files]" in s and "+ new a" in s)

        self.send_keys(bid, "b")
        forced = self.wait_info(bid, lambda d: d["last_right_w"] < 103, render=False)
        self.assertLess(forced["last_right_w"], 103)
        self.wait_capture(bid, lambda s: "b.txt" in s and "+ new a" in s)

        split = self.wait_info(bid, lambda d: d["last_width"] == 104, size=(104, 24))
        self.assertLess(split["last_right_w"], 104)
        screen = self.wait_capture(bid, lambda s: "b.txt" in s and "+ new a" in s)
        self.assertGreaterEqual(cell(screen, "+ new a")[1], 104 - split["last_right_w"])

    def test_cross_mode_anchor_continuity_overflow_and_short_viewport(self):
        base_lines = [f"-- filler line {i:04d}: local slot = {i}" for i in range(1, 80)]
        base_lines[9] = 'local msg = "old very long payload line for horizontal overflow marker verification across narrow and wide panes"'
        base_lines[59] = "local anchor_old = 1"
        (self.main / "anchor.lua").write_text("\n".join(base_lines) + "\n")
        self.git("add", "anchor.lua", cwd=self.main)
        self.commit(self.main, "anchor seed")

        new_lines = list(base_lines)
        new_lines[9] = 'local msg = "new very long payload line for horizontal overflow marker verification across narrow and wide panes!"'
        new_lines[59] = "local anchor_new = 2"
        (self.main / "anchor.lua").write_text("\n".join(new_lines) + "\n")

        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d["selected_path"] == "anchor.lua" and d["last_width"] == 180, size=(180, 45))
        self.send_keys(bid, "tab")
        self.wait_info(bid, lambda d: d["focus"] == "diff", render=False)
        # Jump to hunk 2 (around line 60) in SBS.
        self.send_keys(bid, "]", "]")
        h2_sbs = self.wait_info(bid, lambda d: d["effective_layout"] == "sbs" and d["current_hunk"] == 2, render=False)
        start_cursor = h2_sbs["diff_cursor"]
        self.wait_capture(bid, lambda s: "anchor_new" in s)

        # Sweep across breakpoints and verify the active logical line stays visible with zero drift on return.
        for w, h, expected_layout in ((120, 30, "unified"), (90, 24, "unified"), (79, 24, "unified"), (44, 24, "unified"), (180, 45, "sbs")):
            di = self.wait_info(bid, lambda d: d["last_width"] == w and d["last_height"] == h, size=(w, h))
            self.assertEqual(di["effective_layout"], expected_layout)
            screen = self.capture(bid)
            self.assertTrue("anchor_new" in screen or "anchor_old" in screen, f"Anchor lost at {w}x{h}:\n{screen}")
        end_info = self.diff_info(bid)
        self.assertEqual(end_info["diff_cursor"], start_cursor)

        # Overflow indicators: jump to top long line at 44x24, verify ▸, pan right -> ◂ + col+4, reset -> no ◂.
        self.diff_resize(bid, 44, 24)
        self.wait_info(bid, lambda d: d["last_width"] == 44, render=False)
        self.send_keys(bid, "g")
        clipped = self.wait_capture(bid, lambda s: "▸" in s)
        self.assertNotIn("◂", clipped)
        self.send_keys(bid, "l")
        panned = self.wait_capture(bid, lambda s: "◂" in s and "col+4" in s)
        self.assertIn("◂", panned)
        self.send_keys(bid, "0")
        reset = self.wait_capture(bid, lambda s: "◂" not in s and "col+4" not in s)
        self.assertIn("▸", reset)

        # Short viewport (60x12): stacked file list compresses to 1 row so at least 6 diff rows fit.
        self.diff_resize(bid, 60, 12)
        self.wait_info(bid, lambda d: d["last_width"] == 60 and d["last_height"] == 12, render=False)
        short = self.capture(bid).splitlines()
        self.assertEqual(len(short), 12)
        self.assertIn("anchor.lua", short[1])
        self.assertIn("anchor.lua", short[2])  # subheader immediately follows 1-row stacked file list

    def test_narrow_diff_scroll_regions(self):
        for i in range(10):
            (self.main / f"file{i}.txt").write_text(f"preview {i}\n" + "line\n" * 20)
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d["last_width"] == 32 and d["file_count"] == 10, size=(32, 15))
        screen = self.wait_capture(bid, lambda s: "file1.txt" in s and "+ preview 0" in s)

        def wheel_down(text):
            y = next(i for i, line in enumerate(screen.splitlines(), 1) if text in line)
            self.rex("send", "-s", self.sid, "-b", bid, f"\x1b[<65;5;{y}M", raw=True)

        wheel_down("file1.txt")
        screen = self.wait_capture(bid, lambda s: "file0.txt" not in s and "+ preview 4" in s)
        wheel_down("+ preview 4")
        scrolled = self.wait_info(bid, lambda d: d["diff_scroll"] > 1, render=False)
        self.assertEqual(scrolled["selected_path"], "file4.txt")
        self.send_keys(bid, "/", "8")
        self.wait_capture(bid, lambda s: "/ 8" in s and "+ preview 8" in s)
        self.diff_resize(bid, 32, 6)
        self.wait_capture(bid, lambda s: "/ 8" in s and "file8.txt" in s and "+ preview 8" in s)
        self.diff_resize(bid, 32, 5)
        self.wait_info(bid, lambda d: d["last_height"] == 5 and d["focus"] == "diff", render=False)
        self.wait_capture(bid, lambda s: "/ 8" not in s and "+ preview 8" in s)

    def test_minimal_install_without_diff(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as td:
            minimal = Path(td).resolve()
            shutil.copy(ROOT / "rexue.lua", minimal)
            shutil.copy(ROOT / "examples/rexue.toml", minimal)
            (minimal / "init.lua").write_text(
                'do\n'
                '  local dir = rex.fs.script_dir()\n'
                '  dofile(dir .. "/rexue.lua")(dir .. "/rexue.toml")\n'
                'end\n'
            )
            p = subprocess.run(
                ["rex", "config", "check", minimal / "init.lua", "--json"],
                capture_output=True, env=self.env, text=True, timeout=15,
            )
            self.assertEqual(p.returncode, 0, p.stderr + p.stdout)
            report = json.loads(p.stdout)
            self.assertFalse(report.get("diagnostics"), report)
            self.assertEqual({a["name"] for a in report["actions"]}, {"rexue_projects", "rexue_worktrees"})
            self.assertFalse(report.get("plugins"), report)

    def test_performance_large_repo_and_pathological_line(self):
        # 50 changed files, one 2,000+ line diff, one 5,000-char pathological single line.
        big_dir = self.main / "bulk"
        big_dir.mkdir()
        for i in range(48):
            (big_dir / f"file_{i:02d}.lua").write_text(f"local v = {i}\nreturn v\n")
        big_base = [f"local item_{i} = {i}" for i in range(1, 2101)]
        (self.main / "z_large.lua").write_text("\n".join(big_base) + "\n")
        path_old = " ".join(f"a{i}b" for i in range(1000))  # ~5,000 chars
        (self.main / "z_pathological.lua").write_text(path_old + "\n")
        self.git("add", ".", cwd=self.main)
        self.commit(self.main, "bulk base")

        for i in range(48):
            (big_dir / f"file_{i:02d}.lua").write_text(f"local v = {i + 100}\nreturn v\n")
        big_new = [f"local item_{i} = {i + 10000}" for i in range(1, 2101)]
        (self.main / "z_large.lua").write_text("\n".join(big_new) + "\n")
        path_new = " ".join(f"x{i}y" for i in range(1000))
        (self.main / "z_pathological.lua").write_text(path_new + "\n")

        t0 = time.monotonic()
        diff_bid = self.open_diff()["block_ids"][0]
        info = self.wait_info(diff_bid, lambda d: d.get("file_count") == 50 and d.get("last_width", 0) > 0, timeout=15)
        open_ms = (time.monotonic() - t0) * 1000.0
        self.assertIsNone(info.get("error"))
        screen = self.capture(diff_bid)
        self.assertNotIn("watchdog", screen.lower())
        self.assertNotIn("panic", screen.lower())

        # Cold single-key wrap-around: p -> z_pathological.lua, then p -> z_large.lua.
        t1 = time.monotonic()
        self.send_keys(diff_bid, "p")
        path_info = self.wait_info(diff_bid, lambda d: d.get("selected_path") == "z_pathological.lua", render=False, timeout=15)
        path_ms = (time.monotonic() - t1) * 1000.0
        self.assertIsNone(path_info.get("error"))

        t2 = time.monotonic()
        self.send_keys(diff_bid, "p")
        large_info = self.wait_info(diff_bid, lambda d: d.get("selected_path") == "z_large.lua", render=False, timeout=15)
        large_ms = (time.monotonic() - t2) * 1000.0
        self.assertIsNone(large_info.get("error"))
        self.assertGreaterEqual(large_info["view_row_count"], 2000)

        # Toggle to SBS on the 2,100-line diff, then switch to pathological line in SBS.
        self.send_keys(diff_bid, "v")
        sbs = self.wait_info(diff_bid, lambda d: d.get("effective_layout") == "sbs", render=False)
        self.assertIsNone(sbs.get("error"))
        self.send_keys(diff_bid, "n")
        self.wait_info(diff_bid, lambda d: d.get("selected_path") == "z_pathological.lua", render=False)
        final_screen = self.capture(diff_bid)
        self.assertNotIn("watchdog", final_screen.lower())
        self.assertNotIn("panic", final_screen.lower())
        print(
            f"\n[perf] open_50_files={open_ms:.1f}ms "
            f"cold_switch_5000_char_line={path_ms:.1f}ms "
            f"cold_switch_2100_lines={large_ms:.1f}ms ({large_info['view_row_count']} rows)",
            flush=True,
        )

    def test_redesign_unified_syntax_chrome_filter_conflict_mouse_and_warnings(self):
        # Rust file (distinct keyword/type/constant/func/number/string) + conflict + extra file for filter.
        (self.main / "src").mkdir()
        (self.main / "src/alpha.rs").write_text(
            "pub struct Config { pub n: usize }\n"
            "const LIMIT: usize = 10;\n"
            "fn run() -> bool { true }\n"
        )
        (self.main / "src/beta.txt").write_text("one\n")
        (self.main / "merge.txt").write_text("base\n")
        self.git("add", ".", cwd=self.main)
        self.commit(self.main, "redesign seed")

        self.git("checkout", "-q", "-b", "other", cwd=self.main)
        (self.main / "merge.txt").write_text("theirs\n")
        self.git("add", "merge.txt", cwd=self.main)
        self.commit(self.main, "theirs")
        self.git("checkout", "-q", "main", cwd=self.main)
        (self.main / "merge.txt").write_text("ours\n")
        self.git("add", "merge.txt", cwd=self.main)
        self.commit(self.main, "ours")
        subprocess.run(
            ["git", "-C", self.main, "-c", "user.name=Test", "-c", "user.email=test@example.org", "merge", "other"],
            capture_output=True, env=self.env, text=True,
        )
        (self.main / "src/alpha.rs").write_text(
            "pub struct Config { pub n: usize }\n"
            "const LIMIT: usize = 20;\n"
            "fn run() -> bool { false }\n"
        )
        (self.main / "src/beta.txt").write_text("two\n")

        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d.get("file_count") == 3 and d.get("last_width", 0) > 0, size=(120, 28))
        # Default "auto" renders adaptive TrueColor; switch to "ansi" to test terminal ANSI inheritance.
        self.rex("block", "call", "-s", self.sid, "-b", bid, "set_scheme", json.dumps({"scheme": "ansi"}), raw=True)
        self.wait_info(bid, lambda d: d.get("scheme") == "ansi", render=False)

        # Conflict markers use terminal yellow in both schemes.
        self.select_file(bid, "merge.txt")
        self.wait_capture(bid, lambda s: "<<<<<<<" in s)
        conflict_vt = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(conflict_vt, "<<<<<<<"), [{"38;5;11", "48;2;43;29;8"}])
        self.assertIn({"1", "38;5;11", "48;2;43;29;8"}, self.vt_styles(conflict_vt, "+ "))
        self.set_diff_theme(bid, scheme="light")
        conflict_vt = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(conflict_vt, "<<<<<<<"), [{"38;5;3", "48;2;255;242;212"}])
        self.assertIn({"1", "38;5;3", "48;2;255;242;212"}, self.vt_styles(conflict_vt, "+ "))

        # Unified syntax keeps types and constants distinct across live theme changes.
        self.select_file(bid, "src/alpha.rs")
        self.wait_capture(bid, lambda s: "Config" in s and "LIMIT" in s)
        uni_vt = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(uni_vt, "Config"), [{"38;5;3"}])
        self.assertEqual(self.vt_styles(uni_vt, "LIMIT"),
                         [{"38;5;6", "48;2;253;230;239"}, {"38;5;6", "48;2;220;245;235"}])
        self.set_diff_theme(bid, scheme="dark")
        uni_vt = self.auto_vt(bid)
        self.assertEqual(self.vt_styles(uni_vt, "Config"), [{"38;5;11"}])
        self.assertEqual(self.vt_styles(uni_vt, "LIMIT"),
                         [{"38;5;14", "48;2;42;13;25"}, {"38;5;14", "48;2;7;36;29"}])

        # Steady 3-row chrome across sbs <-> unified and sidebar toggle (first code row index stays identical).
        def first_code_row(text):
            return next(i for i, ln in enumerate(text.splitlines()) if "Config" in ln)
        uni_row = first_code_row(self.capture(bid))
        self.send_keys(bid, "v")
        self.wait_info(bid, lambda d: d.get("effective_layout") == "sbs", render=False)
        sbs_row = first_code_row(self.capture(bid))
        self.send_keys(bid, "b")
        self.wait_info(bid, lambda d: d.get("show_sidebar") is False, render=False)
        sbs_noside_row = first_code_row(self.capture(bid))
        self.assertEqual((uni_row, sbs_row, sbs_noside_row), (2, 2, 2))
        self.send_keys(bid, "b", "v", "v")
        self.wait_info(bid, lambda d: d.get("show_sidebar") is True and d.get("layout_pref") == "auto", render=False)

        # Minimap rail shown on wide right_w (>=60) and hidden on narrow right_w (<60).
        self.diff_resize(bid, 120, 28)
        self.wait_info(bid, lambda d: d.get("last_right_w", 0) >= 60, render=False)
        wide_body = self.capture(bid).splitlines()[3]
        self.assertIn(wide_body[-1], ("│", "█", "▐", " "), f"Unexpected rail char: {wide_body[-1]!r}")

        # Sidebar `/` live file filter: filter to beta, Enter opens it, Esc clears filter.
        self.send_keys(bid, "/")
        time.sleep(0.04)
        self.send_keys(bid, "b", "e", "t", "a")
        self.wait_capture(bid, lambda s: "/ beta" in s and "beta.txt" in s)
        self.send_keys(bid, "enter")
        self.wait_info(bid, lambda d: d.get("selected_path") == "src/beta.txt", render=False)
        self.send_keys(bid, "esc")
        self.wait_info(bid, lambda d: d.get("file_count") == 3 and d.get("tree_row_count", 0) >= 5, render=False)

        # Mouse wheel & click on diff/sidebar emit zero errors or warnings.
        self.rex("send", "-s", self.sid, "-b", bid, "\x1b[<65;90;10M", raw=True)
        self.rex("send", "-s", self.sid, "-b", bid, "\x1b[<0;12;5M", raw=True)
        time.sleep(0.08)

        # Zero server warnings from frame:list / ignored fields / mouse handler.
        self.log.flush()
        self.log.seek(0)
        log_text = self.log.read()
        self.assertNotIn("ignored unknown fields", log_text)
        self.assertNotIn("n must be a number", log_text)

    def test_ui_and_interaction_regressions(self):
        # 1. Diff: auto-collapsed b toggle, footer nav key, ctrl modifier guard, filter backspace, help scroll, empty line hscroll.
        (self.main / "alpha.lua").write_text("local a = 1\n\nreturn a\n")
        (self.main / "beta.lua").write_text("local b = 1\nreturn b\n")
        self.git("add", ".")
        self.commit(self.main, "ui-reg")
        (self.main / "alpha.lua").write_text("local a = 2\n\nreturn a\n")
        (self.main / "beta.lua").write_text("local b = 2\nreturn b\n")
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d.get("file_count") == 2, size=(90, 24))
        # Auto-collapsed band (80-103): footer says "b files", not "Tab files".
        cap90 = self.capture(bid)
        self.assertIn("b files", cap90.splitlines()[-1])
        self.assertNotIn("Tab files", cap90.splitlines()[-1])
        # Toggling b open and closed in 80-103 visually collapses at 90 and restores sidebar at 120.
        self.send_keys(bid, "b")
        self.wait_capture(bid, lambda s: "Tab files" in s.splitlines()[-1])
        self.send_keys(bid, "b")
        self.wait_capture(bid, lambda s: "b files" in s.splitlines()[-1])
        self.diff_resize(bid, 120, 24)
        self.wait_capture(bid, lambda s: "Tab files" in s.splitlines()[-1])
        # Ctrl+C must NOT trigger bare 'c' theme cycle.
        self.rex("send-key", "-s", self.sid, "-b", bid, "ctrl+c", raw=True)
        time.sleep(0.05)
        self.assertNotIn("Theme:", self.capture(bid))
        # Empty line must NOT display '◂' when horizontally scrolled.
        self.select_file(bid, "alpha.lua")
        self.wait_capture(bid, lambda s: "local a = 2" in s)
        self.send_keys(bid, "shift+l")
        self.wait_info(bid, lambda d: d.get("hscroll") == 16, render=False)
        hs_lines = self.capture(bid).splitlines()
        self.assertFalse(any(ln.rstrip().endswith("◂") for ln in hs_lines[2:-1]))
        self.send_keys(bid, "0")
        # Filter narrows preview to beta.lua; backspace restores full tree while keeping beta.lua selected.
        self.send_keys(bid, "/")
        self.rex("send", "-s", self.sid, "-b", bid, "beta", raw=True)
        self.wait_info(bid, lambda d: d.get("selected_path") == "beta.lua" and d.get("tree_row_count") == 2, render=False)
        self.send_keys(bid, "backspace", "backspace", "backspace", "backspace")
        self.wait_info(bid, lambda d: d.get("tree_row_count") == 3 and d.get("selected_path") == "beta.lua", render=False)
        self.wait_capture(bid, lambda s: "alpha.lua" in s and "local b = 2" in s)
        self.send_keys(bid, "esc")
        # Help overlay scrolls on short pane.
        self.diff_resize(bid, 90, 12)
        self.send_keys(bid, "shift+/")
        self.wait_capture(bid, lambda s: "Keyboard Shortcuts" in s and "1-" in s)
        self.send_keys(bid, "j", "j", "j", "j", "j", "j", "j", "j", "j", "j", "j", "j")
        self.wait_capture(bid, lambda s: "Toggle help" in s)
        self.send_keys(bid, "esc")

    def test_unified_exact_width_and_filtered_band_toggle(self):
        # Item 4: at 90x14 with gw=3 and rail, 76*'A'+'YZ' (78 cols) fits exactly; 77*'A'+'YZ' overflows with ▸.
        lines = [f"pad line {i}" for i in range(1, 100)]
        exact = "A" * 76 + "YZ"
        over1 = "A" * 77 + "YZ"
        (self.main / "alpha.lua").write_text("\n".join(lines + [exact + "x", over1 + "x"]) + "\n")
        (self.main / "beta.lua").write_text("local b = 1\n")
        self.git("add", ".")
        self.commit(self.main, "width-band")
        (self.main / "alpha.lua").write_text("\n".join(lines + [exact, over1]) + "\n")
        (self.main / "beta.lua").write_text("local b = 2\n")
        bid = self.open_diff()["block_ids"][0]
        self.wait_info(bid, lambda d: d.get("file_count") == 2, size=(90, 14))
        self.select_file(bid, "alpha.lua")
        self.wait_capture(bid, lambda s: "│100" in s)
        scr = self.capture(bid).splitlines()
        row_exact = next(ln for ln in scr if "│100" in ln and "+ " in ln)
        row_over1 = next(ln for ln in scr if "│101" in ln and "+ " in ln)
        self.assertIn("YZ", row_exact, row_exact)
        self.assertNotIn("▸", row_exact, row_exact)
        self.assertIn("▸", row_over1, row_over1)
        # Compact narrow layout (w=70) still renders cleanly without prefix breakage.
        self.diff_resize(bid, 70, 14)
        self.wait_capture(bid, lambda s: "YZ" in s or "▸" in s)
        self.diff_resize(bid, 90, 24)
        self.wait_capture(bid, lambda s: "b files" in s.splitlines()[-1])

        # Item 5: non-empty filter must NOT prevent 'b' from collapsing/reopening sidebar in 80-103 band.
        self.send_keys(bid, "/")
        self.rex("send", "-s", self.sid, "-b", bid, "alp", raw=True)
        self.wait_capture(bid, lambda s: "alpha.lua" in s and "beta.lua" not in s)
        self.send_keys(bid, "enter")
        self.wait_capture(bid, lambda s: "Tab files" in s.splitlines()[-1])
        self.send_keys(bid, "b")
        self.wait_capture(bid, lambda s: "b files" in s.splitlines()[-1])
        self.send_keys(bid, "b")
        self.wait_capture(bid, lambda s: "Tab files" in s.splitlines()[-1] and "alpha.lua" in s and "beta.lua" not in s)
        self.send_keys(bid, "b")
        self.wait_capture(bid, lambda s: "b files" in s.splitlines()[-1])
        # Resizing wide restores sidebar automatically with filter preserved.
        self.diff_resize(bid, 120, 24)
        self.wait_capture(bid, lambda s: "Tab files" in s.splitlines()[-1] and "alpha.lua" in s and "beta.lua" not in s)


class RexueTasks(RexueBase):
    # Exercise the installed rexue_tasks action and block plugin on a private Rex server.
    config = "init.lua"

    def setUp(self):
        super().setUp()
        self.wait_for_plugin("com.rexue.tasks.view")
        self.tasks_file = self.home / ".rex/tasks/tasks.md"
        self.original = self.focus()
        # Use a session outside any Git repository for Tasks checks.
        non_git = self.home / "plain"
        non_git.mkdir()
        self.plain_sid = self.rex("new", "plain", "-c", non_git)["session_id"]
        self.plain_bid = self.focus(self.plain_sid)[1]
        self.ready(self.plain_bid, non_git)
        self.pane = self.open_tasks("cli", self.plain_sid, self.plain_bid)["block_ids"][0]
        self.resize(44, 24)

    def open_tasks(self, origin="cli", sid=None, bid=None):
        return self.rex("do", "rexue_tasks", "--origin", origin, "-s", sid or self.plain_sid,
                        "-b", bid or self.plain_bid)

    def call(self, method, args=None, bid=None, sid=None):
        raw = self.rex("block", "call", "-s", sid or self.plain_sid,
                       "-b", bid or self.pane, method,
                       *([json.dumps(args)] if args is not None else []), raw=True)
        return json.loads(raw)

    def info(self, bid=None, sid=None):
        return self.call("info", bid=bid, sid=sid)

    def resize(self, cols, rows=24, bid=None):
        self.call("resize", {"columns": cols, "rows": rows}, bid=bid)

    def screen(self, bid=None, trim=True):
        args = ["capture", "-s", self.plain_sid, "-b", bid or self.pane]
        if trim:
            args.append("--trim")
        return self.rex(*args, raw=True)

    def keys(self, *args, bid=None):
        self.rex("send-key", "-s", self.plain_sid, "-b", bid or self.pane, *args, raw=True)

    def enter_text(self, text, bid=None):
        self.rex("send", "-s", self.plain_sid, "-b", bid or self.pane, "--", text, raw=True)

    def paste_event(self, text, bid=None):
        event = {"type": "paste", "payload": {"text": text}}
        self.rex("api", "call", "-s", self.plain_sid, "block.event",
                 json.dumps({"block_id": bid or self.pane, "event": event}), raw=True)

    def click_at(self, x, y, bid=None):
        # block.event uses zero-based coordinates.
        event = {"type": "mouse", "payload": {"button": "left", "kind": "press", "x": x, "y": y}}
        self.rex("api", "call", "-s", self.plain_sid, "block.event",
                 json.dumps({"block_id": bid or self.pane, "event": event}), raw=True)

    def wheel_at(self, x, y, dy, bid=None):
        event = {"type": "mouse", "payload": {"kind": "wheel", "x": x, "y": y, "dy": dy}}
        self.rex("api", "call", "-s", self.plain_sid, "block.event",
                 json.dumps({"block_id": bid or self.pane, "event": event}), raw=True)

    def server_warn_errors(self):
        self.log.flush()
        self.log.seek(0)
        return [
            line for line in self.log.read().splitlines()
            if " WARN " in line or " ERROR " in line or "lua error" in line.lower()
        ]

    def cell_width(self, text):
        import unicodedata
        total = 0
        for ch in text:
            if unicodedata.combining(ch):
                continue
            total += 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1
        return total

    def test_open_outside_git_reuse_float_and_persist(self):
        # Opened outside any Git repo as a right split (ratio 0.7).
        window, = self.snapshot(self.plain_sid)["windows"]
        tiled, = window["layers"]
        self.assertEqual(tiled["kind"], "tiled")
        split = tiled["layout"]["split"]
        self.assertEqual(split["direction"], "horizontal")
        self.assertAlmostEqual(split["ratio"], 0.7, places=2)
        self.assertEqual(split["before"]["block_id"], self.plain_bid)
        self.assertEqual(split["after"]["block_id"], self.pane)
        self.assertEqual(self.focus(self.plain_sid), (window["window_id"], self.pane))

        # Add a task and verify persistence across close & reopen.
        self.keys("a")
        self.enter_text("First task")
        self.keys("enter")
        self.wait(lambda: self.info()["count"] == 1)
        self.assertTrue(self.tasks_file.exists())
        self.assertIn("- [ ] First task", self.tasks_file.read_text())

        # Reuse from both Palette and CLI focuses and refreshes existing pane.
        self.tasks_file.write_text("- [ ] First task\n- [x] External task\n")
        self.rex("focus", self.plain_bid, "-s", self.plain_sid, raw=True)
        for origin in ("palette", "cli"):
            again = self.open_tasks(origin, self.plain_sid, self.plain_bid)
            self.assertTrue(again["reused"])
            self.assertEqual(again["block_ids"], [self.pane])
            self.assertEqual(self.focus(self.plain_sid), (window["window_id"], self.pane))
        self.wait(lambda: self.info()["count"] == 2 and self.info()["done_count"] == 1)

        # Float + minimize existing Tasks block, then reuse raises/restores and focuses it.
        self.rex("api", "call", "-s", self.plain_sid, "session.float_block",
                 json.dumps({"block_id": self.pane, "bounds": [0.1, 0.1, 0.6, 0.6]}), raw=True)
        flayer = self.snapshot(self.plain_sid)["windows"][0]["layers"][1]
        self.rex("api", "call", "-s", self.plain_sid, "session.set_layer_state",
                 json.dumps({"layer_id": flayer["layer_id"], "state": "minimized"}), raw=True)
        self.assertEqual(self.focus(self.plain_sid), (window["window_id"], self.plain_bid))
        restored = self.open_tasks("palette", self.plain_sid, self.plain_bid)
        self.assertTrue(restored["reused"])
        self.assertEqual(restored["block_ids"], [self.pane])
        self.assertEqual(self.focus(self.plain_sid), (window["window_id"], self.pane))
        self.assertEqual(self.snapshot(self.plain_sid)["windows"][0]["layers"][1].get("state", "normal"), "normal")

        # Separate tab opens its own Tasks pane without stealing the first tab's pane.
        tab2 = self.rex("window", "new", "tab2", "-s", self.plain_sid, "-c", self.home)
        bid2 = tab2["block_ids"][0]
        pane2 = self.open_tasks("palette", self.plain_sid, bid2)["block_ids"][0]
        self.assertNotEqual(pane2, self.pane)

        # Close and reopen persists ~/.rex/tasks/tasks.md.
        self.rex("focus", self.pane, "-s", self.plain_sid, raw=True)
        self.rex("block", "send-key", "-s", self.plain_sid, "-b", self.pane,
                 "--action", "press", "q", raw=True)
        self.wait(lambda: self.focus(self.plain_sid) == (window["window_id"], self.plain_bid))
        reopened = self.open_tasks("cli", self.plain_sid, self.plain_bid)["block_ids"][0]
        self.assertNotEqual(reopened, self.pane)
        self.wait(lambda: self.info(bid=reopened)["count"] == 2)
        self.assertEqual([t["text"] for t in self.info(bid=reopened)["tasks"]],
                         ["First task", "External task"])
        self.assertEqual(self.server_warn_errors(), [])

    def test_zero_rgb_theme_and_strikethrough(self):
        self.keys("a")
        self.enter_text("Open item")
        self.keys("enter")
        self.keys("a")
        self.enter_text("Done item")
        self.keys("enter", "space")
        self.wait(lambda: self.info()["count"] == 2 and self.info()["done_count"] == 1)

        # Default "cyber" renders NIGHTWIRE TrueColor RGB, diamond checkboxes, and segmented progress bar.
        rgb_re = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
        light_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;[1-6]m")
        dark_ansi_re = re.compile(r"\x1b\[[0-9;]*38;5;(?:9|10|11|12|13|14)m")
        dim_re = re.compile(r"\x1b\[(?:[0-9;]*;)?2(?:;|m)")
        rev_re = re.compile(r"\x1b\[(?:[0-9;]*;)?7(?:;|m)")
        ansi_strip = re.compile(r"\x1b\[[0-9;]*m")

        self.assertEqual(self.info()["scheme"], "auto")
        self.call("set_theme", {"scheme": "dark"})
        cyber_vt = self.call("format", {"format": "vt"})["content"]
        self.assertIsNotNone(rgb_re.search(cyber_vt), f"missing NIGHTWIRE RGB in dark auto tasks:\n{cyber_vt!r}")
        self.assertIn("48;2;7;9;15", cyber_vt)
        self.call("set_theme", {"scheme": "light"})
        light_auto_vt = self.call("format", {"format": "vt"})["content"]
        self.assertIn("48;2;247;249;253", light_auto_vt)
        self.assertNotIn("48;2;7;9;15", light_auto_vt)
        cyber_plain = ansi_strip.sub("", cyber_vt)
        self.assertIn("TASKS", cyber_plain)
        self.assertIn("◇", cyber_plain)
        self.assertIn("◆", cyber_plain)
        self.assertIn("1/2", cyber_plain)
        self.assertIn("┃", cyber_plain)

        # Cycle c: auto -> dark -> light -> ansi -> auto, then enter ansi.
        self.keys("c")
        self.wait(lambda: self.info()["scheme"] == "dark")
        self.keys("c")
        self.wait(lambda: self.info()["scheme"] == "light")
        self.keys("c")
        self.wait(lambda: self.info()["scheme"] == "ansi")
        self.keys("c")
        self.wait(lambda: self.info()["scheme"] == "auto")
        self.call("set_scheme", {"scheme": "ansi"})
        self.keys("esc")

        vts = {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            self.call("set_theme", {"scheme": scheme})
            self.call("refresh")
            vt = self.call("format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(vt), f"RGB leaked in {scheme} tasks:\n{vt!r}")
            self.assertIsNotNone(ansi_re.search(vt), f"missing ANSI palette in {scheme} tasks:\n{vt!r}")
            self.assertNotIn("▎", vt, f"unexpected left indicator bar in {scheme} tasks")
            plain_lines = [ansi_strip.sub("", ln) for ln in vt.splitlines()]
            vt_lines = vt.splitlines()
            done_idx = next(i for i, ln in enumerate(plain_lines) if "Done item" in ln)
            open_idx = next(i for i, ln in enumerate(plain_lines) if "Open item" in ln)
            hdr_idx = next(i for i, ln in enumerate(plain_lines) if "◔" in ln)
            add_idx = next(i for i, ln in enumerate(plain_lines) if "Add a task" in ln)
            foot1_idx = next(i for i, ln in enumerate(plain_lines) if "add" in ln and "edit" in ln)
            foot2_idx = next(i for i, ln in enumerate(plain_lines) if "move up" in ln)
            # Single left axis alignment across header, checkboxes, + Add a task, and footer keys.
            axes = {
                plain_lines[hdr_idx].index("◔"),
                plain_lines[open_idx].index("☐"),
                plain_lines[done_idx].index("✓"),
                plain_lines[add_idx].index("+"),
                plain_lines[foot1_idx].index("a"),
                plain_lines[foot2_idx].index("K"),
            }
            self.assertEqual(len(axes), 1, f"left axis misaligned at {scheme}: {axes}")
            # Flush edge-to-edge chrome on tall panes (h=24): header row 0, hdr_gap row 1, footer flush at bottom.
            self.assertEqual(self.info()["last_height"], 24)
            self.assertEqual(hdr_idx, 0)
            self.assertEqual(plain_lines[1].strip(), "")
            self.assertEqual(plain_lines[open_idx + 1].strip(), "")
            self.assertEqual(foot2_idx, 23)
            self.assertEqual(len(plain_lines), 24)
            # Completed item uses filled accent ✓ (reverse + ANSI blue) and dimmed text; selected row uses reverse.
            done_line = vt_lines[done_idx]
            self.assertIsNotNone(dim_re.search(done_line), f"done line missing dim in {scheme}: {done_line!r}")
            self.assertIsNotNone(rev_re.search(done_line), f"done/selected line missing reverse in {scheme}: {done_line!r}")
            vts[scheme] = vt
        self.assertNotEqual(vts["light"], vts["dark"])

        # Help overlay also emits zero RGB and tracks light/dark ANSI palettes.
        self.keys("shift+/")
        self.wait(lambda: self.info()["help"])
        hvts = {}
        for scheme, ansi_re in (("light", light_ansi_re), ("dark", dark_ansi_re)):
            self.call("set_theme", {"scheme": scheme})
            self.call("refresh")
            hvt = self.call("format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(hvt), f"RGB leaked in {scheme} help:\n{hvt!r}")
            self.assertIsNotNone(ansi_re.search(hvt), f"missing ANSI palette in {scheme} help:\n{hvt!r}")
            hvts[scheme] = hvt
        self.assertNotEqual(hvts["light"], hvts["dark"])
        self.keys("esc")
        self.wait(lambda: not self.info()["help"])

    def test_add_edit_sanitize_toggle_reorder_delete_undo(self):
        # Empty add submits silently without creating a task.
        self.keys("a", "enter")
        self.wait(lambda: not self.info()["editing"])
        self.assertEqual(self.info()["count"], 0)

        # Inline add with CJK + ASCII + ZWJ emoji & atomic grapheme cursor navigation.
        sample = "a中👨\u200d👩\u200d👧\u200db"
        self.keys("a")
        self.paste_event(sample)
        self.wait(lambda: self.info()["edit_text"] == sample)
        end_pos = len(sample.encode("utf-8"))
        self.assertEqual(self.info()["edit_cursor"], end_pos)
        # Verify exact atomic step back over 'b', ZWJ family, '中', 'a'.
        positions = [self.info()["edit_cursor"]]
        for _ in range(4):
            self.keys("left")
            positions.append(self.info()["edit_cursor"])
        self.assertEqual(positions, [end_pos, end_pos - 1, 4, 1, 0])
        self.keys("enter")
        self.wait(lambda: self.info()["count"] == 1)

        # Paste newline/tab normalization & control-char rejection.
        self.keys("a")
        self.paste_event("line1\nline2\tpart3")
        self.wait(lambda: self.info()["edit_text"] == "line1 line2 part3")
        self.paste_event("bad\x1b[31m\x07")
        self.wait(lambda: "control characters" in (self.info().get("notice") or ""))
        self.assertEqual(self.info()["edit_text"], "line1 line2 part3")
        self.keys("enter")
        self.wait(lambda: self.info()["count"] == 2)

        # Esc cancels edit; empty submit on edit keeps original text.
        self.keys("e")
        self.paste_event(" draft")
        self.wait(lambda: self.info()["edit_text"].endswith(" draft"))
        self.keys("esc")
        self.wait(lambda: not self.info()["editing"])
        self.assertEqual(self.info()["tasks"][1]["text"], "line1 line2 part3")

        self.keys("e", "ctrl+a", "ctrl+k", "enter")
        self.wait(lambda: not self.info()["editing"])
        self.assertEqual(self.info()["tasks"][1]["text"], "line1 line2 part3")
        self.assertIn("kept original", self.info().get("notice") or "")

        # Add a third task, toggle done (stays in place, header counter updates).
        self.keys("a")
        self.paste_event("Third")
        self.keys("enter")
        self.wait(lambda: self.info()["count"] == 3)
        self.keys("k")  # select index 2 ("line1 line2 part3")
        self.wait(lambda: self.info()["selected_index"] == 2)
        self.keys("space")
        self.wait(lambda: self.info()["done_count"] == 1)
        self.assertEqual([t["done"] for t in self.info()["tasks"]], [False, True, False])
        self.assertIn("1/3", next(ln for ln in self.screen().splitlines() if "TASKS" in ln))

        # K/J reorder and boundary no-ops.
        self.keys("shift+k")
        self.wait(lambda: self.info()["tasks"][0]["text"] == "line1 line2 part3")
        self.assertEqual(self.info()["selected_index"], 1)
        self.keys("shift+k")  # boundary no-op at top
        self.assertEqual(self.info()["selected_index"], 1)
        self.assertEqual(self.info()["tasks"][0]["text"], "line1 line2 part3")
        self.keys("shift+j", "shift+j")
        self.wait(lambda: self.info()["tasks"][2]["text"] == "line1 line2 part3")
        self.assertEqual(self.info()["selected_index"], 3)
        self.keys("shift+j")  # boundary no-op at bottom
        self.assertEqual(self.info()["selected_index"], 3)

        # Delete immediately (no confirmation), undo restores at original index with done state.
        self.keys("k")  # index 2 ("Third")
        self.wait(lambda: self.info()["selected_index"] == 2)
        self.keys("d")
        self.wait(lambda: self.info()["count"] == 2 and self.info()["can_undo_delete"])
        self.assertEqual([t["text"] for t in self.info()["tasks"]], [sample, "line1 line2 part3"])
        self.keys("u")
        self.wait(lambda: self.info()["count"] == 3 and not self.info()["can_undo_delete"])
        self.assertEqual([t["text"] for t in self.info()["tasks"]], [sample, "Third", "line1 line2 part3"])
        self.assertEqual(self.info()["selected_index"], 2)

        # Delete & undo done task preserves done flag at index 3.
        self.keys("j", "d")
        self.wait(lambda: self.info()["count"] == 2 and self.info()["done_count"] == 0)
        self.keys("u")
        self.wait(lambda: self.info()["count"] == 3 and self.info()["done_count"] == 1)
        self.assertTrue(self.info()["tasks"][2]["done"])

    def test_resize_indent_gutter_footer_and_scroll_anchor(self):
        items = [
            f"- [{'x' if i in (1, 4) else ' '}] Task {i}: 中英文混排 wrapping check for long sidebar line {i} 🚀"
            for i in range(1, 13)
        ]
        self.tasks_file.parent.mkdir(parents=True, exist_ok=True)
        self.tasks_file.write_text("\n".join(items) + "\n")
        self.call("refresh")
        self.wait(lambda: self.info()["count"] == 12)

        for w in (24, 32, 44, 80):
            with self.subTest(width=w):
                self.resize(w, 12)
                self.wait(lambda: self.info()["last_width"] == w)
                lines = self.screen(trim=False).splitlines()
                self.assertEqual(self.info()["last_height"], 12)
                self.assertEqual(len(lines), 12)
                # Flush edge-to-edge chrome at h=12: header on row 0, no dead top/bot stripes, hdr_gap=0.
                self.assertIn("TASKS", lines[0])
                pad_x = 2 if w >= 36 else (1 if w >= 24 else 0)
                gap_after_icon = 2 if w >= 32 else 1
                text_col = pad_x + 1 + gap_after_icon
                # Adaptive footer: 1 row at w >= 54, 2 rows at w < 54.
                foot_h = 1 if w >= 54 else 2
                body = lines[1:-foot_h]
                for ln in body:
                    if not ln.strip():
                        continue
                    # 1-col right gutter before scrollbar rail when scrollbar is visible.
                    if ln.endswith(("┃", "│")):
                        before_rail = ln[:-1]
                        self.assertEqual(self.cell_width(before_rail), w - 1, f"w={w} line={ln!r}")
                        self.assertTrue(before_rail.endswith(" "), f"missing gutter before rail at w={w}: {ln!r}")
                    # Continuation lines align under text start (hanging indent).
                    if "◇" not in ln and "◆" not in ln and "☐" not in ln and "✓" not in ln and "Add a task" not in ln:
                        content_prefix = ln[:text_col]
                        if content_prefix.startswith("┃"):
                            self.assertEqual(content_prefix, "┃" + " " * (text_col - 1), f"bad hanging indent at w={w}: {ln!r}")
                        else:
                            self.assertEqual(content_prefix, " " * text_col, f"bad hanging indent at w={w}: {ln!r}")
                # Footer rows never overflow and show all 6 actions without mid-label truncation.
                footer = lines[-foot_h:]
                for fl in footer:
                    self.assertLessEqual(self.cell_width(fl), w, f"footer overflow at w={w}: {fl!r}")
                joined_footer = " ".join(footer)
                for key in ("a", "e", "␣", "d", "K", "J"):
                    self.assertIn(key, joined_footer, f"missing key {key!r} at w={w}: {footer!r}")

        # Scroll anchor stability across resize: 80 -> 44 -> 32 -> 24 -> 80.
        self.resize(80, 10)
        self.wait(lambda: self.info()["last_width"] == 80)
        for _ in range(4):
            self.keys("j")
        self.wheel_at(5, 3, 3)
        self.wait(lambda: self.info()["scroll_row"] > 1)
        anchor_id = self.info()["anchor_id"]
        anchor_sub = self.info()["anchor_subline"]
        self.assertIsNotNone(anchor_id)
        for w in (44, 32, 24, 80):
            self.resize(w, 10)
            self.wait(lambda: self.info()["last_width"] == w)
            st = self.info()
            self.assertEqual((st["anchor_id"], st["anchor_subline"]), (anchor_id, anchor_sub),
                             f"scroll anchor drifted at w={w}: {st}")

        # Toggle & insert above viewport; anchor stays locked on the same task and subline.
        prev_scroll = self.info()["scroll_row"]
        items[0] = items[0].replace("- [x]", "- [ ]", 1)
        items.insert(0, "- [ ] Newly inserted above viewport")
        self.tasks_file.write_text("\n".join(items) + "\n")
        self.call("refresh")
        st = self.info()
        self.assertGreater(st["scroll_row"], prev_scroll)
        self.assertEqual((st["anchor_id"], st["anchor_subline"]), (anchor_id, anchor_sub),
                         f"scroll anchor drifted after change above viewport: {st}")

    def test_mouse_checkbox_and_add_row(self):
        self.tasks_file.parent.mkdir(parents=True, exist_ok=True)
        self.tasks_file.write_text("- [ ] Alpha\n- [ ] Beta\n")
        self.call("refresh")
        self.resize(44, 16)
        self.wait(lambda: self.info()["count"] == 2 and self.info()["last_width"] == 44)
        lines = self.screen().splitlines()

        # Click checkbox (0-based coords) on row 1 ("Alpha") to toggle done.
        alpha_y = next(i for i, ln in enumerate(lines) if "Alpha" in ln)
        alpha_x = self.cell_width(lines[alpha_y][:lines[alpha_y].index("◇")])
        self.click_at(alpha_x, alpha_y)
        self.wait(lambda: self.info()["done_count"] == 1)
        self.assertTrue(self.info()["tasks"][0]["done"])
        self.assertIn("- [x] Alpha", self.tasks_file.read_text())

        # Click "+ Add a task" row to start inline add.
        lines = self.screen().splitlines()
        add_y = next(i for i, ln in enumerate(lines) if "Add a task" in ln)
        add_x = self.cell_width(lines[add_y][:lines[add_y].index("+")])
        self.click_at(add_x, add_y)
        self.wait(lambda: self.info()["editing"] and self.info()["edit_kind"] == "add")
        self.keys("esc")
        self.wait(lambda: not self.info()["editing"])

        # Double-click "Beta" row to enter inline edit.
        lines = self.screen().splitlines()
        beta_y = next(i for i, ln in enumerate(lines) if "Beta" in ln)
        beta_x = self.cell_width(lines[beta_y][:lines[beta_y].index("Beta")])
        self.click_at(beta_x, beta_y)
        self.click_at(beta_x, beta_y)
        self.wait(lambda: self.info()["editing"] and self.info()["edit_kind"] == "edit")
        self.assertEqual(self.info()["edit_text"], "Beta")

    def test_external_reload_and_conflict_keeps_draft(self):
        self.tasks_file.parent.mkdir(parents=True, exist_ok=True)
        self.tasks_file.write_text("- [ ] Original\n")
        self.keys("r")
        self.wait(lambda: self.info()["count"] == 1 and self.info()["tasks"][0]["text"] == "Original")

        # Start editing, modify file externally, submit -> conflict error keeps draft and file.
        self.keys("k", "e")
        self.wait(lambda: self.info()["editing"] and self.info()["edit_kind"] == "edit")
        self.paste_event(" draft")
        self.wait(lambda: self.info()["edit_text"] == "Original draft")
        external = "- [ ] External edit\n- [x] Second\n"
        self.tasks_file.write_text(external)
        self.keys("enter")
        self.wait(lambda: self.info().get("error") is not None)
        st = self.info()
        self.assertIn("changed on disk", st["error"])
        self.assertTrue(st["editing"])
        self.assertEqual(st["edit_text"], "Original draft")
        self.assertEqual(self.tasks_file.read_text(), external)

        # Cancel and press 'r' to reload cleanly.
        self.keys("esc", "r")
        self.wait(lambda: not self.info()["editing"] and self.info().get("error") is None)
        self.assertEqual([t["text"] for t in self.info()["tasks"]], ["External edit", "Second"])
        self.assertEqual(self.info()["done_count"], 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
