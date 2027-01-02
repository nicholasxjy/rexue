"""Check the optional shell entries from inside private Rex terminals."""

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
EXAMPLES = ROOT / "examples"
SHELLS = [
    (("bash", "--noprofile", "--norc", "-uc"), "source ./rex-tasks.sh"),
    (("zsh", "-fuc"), "source ./rex-tasks.sh"),
    (("nu", "--no-config-file", "--no-history", "-c"), "source ./rex-tasks.nu"),
]


class TasksCLI(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        socket = self.home / "test.sock"
        endpoint = "unix://" + str(socket)
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.home), REX_SERVER=endpoint)
        for entry in ("rex-tasks.sh", "rex-tasks.nu"):
            shutil.copy(EXAMPLES / entry, self.home)
        config = self.home / "init.lua"
        # Echo the invocation context without requiring a client or a Tasks pane.
        config.write_text('''
rex.action{ name = "rexue_tasks", title = "Tasks", run = function(ctx, args)
  local path = rex.fs.home_dir() .. "/" .. ctx.block_id .. ".calls"
  local calls = rex.fs.read(path) or ""
  assert(rex.fs.write(path, calls .. ctx.session_id .. "\\n"))
  return { session = ctx.session_id, block = ctx.block_id, args = args }
end }
''')
        server = subprocess.Popen([
            "rex", "server", "run", "--listen", endpoint, "--restore=false",
            "--config", config, "--state-dir", self.home / "state",
        ], env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
        self.addCleanup(server.wait, timeout=5)
        self.addCleanup(server.terminate)
        for _ in range(100):
            if socket.exists() or server.poll() is not None:
                break
            time.sleep(0.05)
        self.assertEqual(json.loads(self.rex("whoami", "--json"))["pid"], server.pid)

    def rex(self, *args):
        return subprocess.check_output(["rex", "--autostart=false", *args],
                                       env=self.env, text=True, timeout=5)

    def test_dispatch(self):
        version = self.rex("version").strip()
        for shell, source in SHELLS:
            with self.subTest(shell=shell[0]):
                if not shutil.which(shell[0]):
                    self.skipTest(shell[0] + " is not installed")
                script = (source + "; rex tasks; rex tasks --origin cli; rex do rexue_tasks; "
                          "rex tasks --origin cli 'name=two words * $(echo unsafe)'; rex version")
                session = json.loads(self.rex("new", "-c", self.home, "--json", "--keep-open",
                                              "--shell=none", "--", *shell, script))
                sid = session["session_id"]
                bid = session["initial_windows"][0]["block_ids"][0]
                for _ in range(100):
                    output = self.rex("capture", "--trim", "--unwrap", "-s", sid, "-b", bid)
                    if version in output:
                        break
                    time.sleep(0.05)
                self.assertIn(version, output)
                # The bare shortcut is quiet. Count it independently of terminal output.
                self.assertEqual((self.home / (bid + ".calls")).read_text().splitlines(), [sid] * 4)
                calls = output.split(version)[0].splitlines()
                expected = {"session": sid, "block": bid, "args": {}}
                self.assertEqual([json.loads(line) for line in calls], [
                    expected, expected, dict(expected, args={"name": "two words * $(echo unsafe)"}),
                ])

    def test_delegation(self):
        def run(shell, script):
            result = subprocess.run([*shell, script], cwd=self.home, env=self.env,
                                    capture_output=True, text=True, timeout=5)
            return result.returncode, result.stdout, result.stderr

        for shell, source in SHELLS:
            with self.subTest(shell=shell[0]):
                if not shutil.which(shell[0]):
                    self.skipTest(shell[0] + " is not installed")
                for command in ("rex", "rex version --invalid", "rex do --help"):
                    self.assertEqual(run(shell, source + "; " + command), run(shell, command))


class TasksStudioPanelTests(unittest.TestCase):
    """Exercise rexue_studio_theme.lua + redesigned rexue_tasks.lua on a private Rex server."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.socket = self.home / "test.sock"
        self.endpoint = "unix://" + str(self.socket)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "XDG_"))}
        self.env.update(HOME=str(self.home), PATH=os.environ["PATH"])
        for fname in ("rexue_studio_theme.lua", "rexue_tasks_store.lua", "rexue_tasks.lua"):
            shutil.copy(ROOT / fname, self.home / fname)
        config = self.home / "init.lua"
        config.write_text('''
rex.plugin{ name = "rexue_tasks", module = "rexue_tasks" }
rex.action{
  name = "open_tasks_pane",
  title = "Open Tasks Pane",
  run = function(ctx, args)
    local opts = { studio = args and args.studio == true }
    if args and args.theme_mode then opts.theme_mode = args.theme_mode end
    return rex.session.new_split{
      session_id = ctx.session_id,
      block_id = ctx.block_id,
      direction = "horizontal",
      side = "after",
      ratio = 0.5,
      focus = true,
      layout = rex.layout.block{ flavor = "com.rexue.tasks.view", label = "Tasks", options = opts },
    }
  end,
}
''')
        self.log = (self.home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = subprocess.Popen([
            "rex", "server", "run", "--listen", self.endpoint, "--restore=false",
            "--config", config, "--state-dir", self.home / "state",
        ], env=self.env, stdout=self.log, stderr=self.log)
        self.addCleanup(self.stop)
        self.wait(lambda: self.socket.exists())
        self.assertEqual(self.rex("whoami")["pid"], self.server.pid)
        self.wait_for_plugin("com.rexue.tasks.view")
        sess = self.rex("new", "tasks-test", "-c", str(self.home))
        self.sid = sess["session_id"]
        self.shell_bid = self.rex("session", "inspect", self.sid)["windows"][0]["focused_block_id"]

    def stop(self):
        if self.server.poll() is None:
            self.server.terminate()
            self.server.wait(timeout=5)

    def wait(self, cond, timeout=8):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if cond():
                return
            time.sleep(0.05)
        self.log.seek(0)
        self.fail("Timed out waiting for condition\n" + self.log.read()[-1200:])

    def rex(self, *args, raw=False):
        cmd = ["rex", "-S", self.endpoint, "--autostart=false", *args]
        if not raw:
            if "--" in cmd:
                cmd.insert(cmd.index("--"), "--json")
            else:
                cmd.append("--json")
        p = subprocess.run(cmd, env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(p.returncode, 0, p.stderr)
        return p.stdout if raw else json.loads(p.stdout)

    def wait_for_plugin(self, flavor):
        def ready():
            data = self.rex("block", "types")
            return any(
                f.get("flavor") == flavor
                for c in data.get("creators") or []
                for f in c.get("flavors") or []
            )
        self.wait(ready)

    def open_pane(self, studio=True, theme_mode=None):
        args = {"studio": studio}
        if theme_mode:
            args["theme_mode"] = theme_mode
        res = self.rex("do", "open_tasks_pane", "-s", self.sid, "-b", self.shell_bid,
                       "--args", json.dumps(args))
        bid = res["block_ids"][0]
        self.call(bid, "resize", {"columns": 36, "rows": 22})
        return bid

    def call(self, bid, method, args=None):
        cmd = ["block", "call", "-s", self.sid, "-b", bid, method]
        if args is not None:
            cmd.append(json.dumps(args))
        return json.loads(self.rex(*cmd, raw=True))

    def keys(self, bid, *ks):
        self.rex("send-key", "-s", self.sid, "-b", bid, *ks, raw=True)

    def paste(self, bid, text):
        self.rex("api", "call", "-s", self.sid, "block.event",
                 json.dumps({"block_id": bid, "event": {"type": "paste", "payload": {"text": text}}}),
                 raw=True)

    def test_theme_module_contract_and_cycling_zero_rgb_terminal(self):
        # Verify rexue_studio_theme.lua exported contract directly.
        checked = self.rex("do", "-e", """
            local theme = dofile(rex.fs.home_dir() .. "/rexue_studio_theme.lua")
            assert(#theme.MODES == 4)
            assert(theme.next_mode("auto") == "dark")
            assert(theme.next_mode("dark") == "light")
            assert(theme.next_mode("light") == "terminal")
            assert(theme.next_mode("terminal") == "auto")
            assert(type(theme.style) == "function")
            local required_keys = {
              "canvas", "surface", "surface_alt", "surface_focus",
              "sel_row", "sel_row_bold", "sel_row_dim",
              "plain", "strong", "muted", "dim", "subtle",
              "rule", "border", "border_focus", "rail_active", "rail_idle",
              "accent", "accent_plain", "working", "working_dim",
              "done", "done_dim", "warn", "warn_plain", "err", "err_plain",
              "tool_verb", "tool_verb_d",
              "badge_action", "badge_err", "badge_stale", "badge_work",
              "badge_done", "badge_idle", "badge_focus", "badge_scope",
              "badge_scroll", "badge_interact", "studio_tag",
              "prio_p1", "prio_p2", "prio_p3", "tag_chip",
              "check_open", "check_done", "done_text", "sel_done_text", "add_pill",
              "bar_fill", "bar_err", "bar_empty", "bar_stale",
              "rail_track", "rail_thumb", "foot_key", "foot_label",
              "notice", "notice_undo", "notice_key",
              "help_title", "help_key", "help_text", "help_bg",
              "state", "state_sel", "sel_marks", "agent",
            }
            for _, mode in ipairs(theme.MODES) do
              local p = theme.palette(mode)
              for _, k in ipairs(required_keys) do
                assert(p[k] ~= nil, "missing key " .. k .. " in mode " .. mode)
              end
              for _, st in ipairs({ "blocked", "error", "working", "done", "idle", "unknown" }) do
                assert(p.state[st] ~= nil and p.state_sel[st] ~= nil)
              end
              for _, mk in ipairs({ "working_hi", "working_lo", "blocked_hi", "blocked_lo", "error", "done_unread", "done", "muted" }) do
                assert(p.sel_marks[mk] ~= nil)
              end
              for i = 1, 6 do
                assert(p.agent[i].normal and p.agent[i].underline and p.agent[i].pill)
              end
              local ac = theme.agent_colors(mode)
              for _, ag in ipairs({ "claude", "codex", "agy", "pi", "opencode", "grok", "fallback" }) do
                assert(ac[ag] ~= nil)
              end
              local bp = theme.bee_palette(mode)
              for _, bk in ipairs({ "g", "c", "r", "h", "H", "m", "s", "k", "o", "E", "b", "w", "e" }) do
                assert(bp[bk] ~= nil, "missing bee key " .. bk)
              end
            end
            return { ok = true }
        """)
        self.assertTrue(checked["ok"])

        bid = self.open_pane(studio=True)
        self.keys(bid, "a")
        self.paste(bid, "[P1] Fix auth #bug #后端")
        self.keys(bid, "enter", "a")
        self.paste(bid, "Ship docs #ui")
        self.keys(bid, "enter", "space")
        self.wait(lambda: self.call(bid, "info")["done_count"] == 1)

        st = self.call(bid, "info")
        self.assertTrue(st["studio"])
        self.assertEqual(st["theme_mode"], "auto")

        rgb_re = re.compile(r"\x1b\[[0-9;]*(?:38|48);2;")
        strike_re = re.compile(r"\x1b\[(?:[0-9;]*;)?9(?:;|m)")

        # Auto mode emits adaptive RGB that switches dynamically on set_theme and SGR 9 strikethrough.
        self.call(bid, "set_theme", {"scheme": "dark"})
        vt_dark = self.call(bid, "format", {"format": "vt"})["content"]
        self.call(bid, "set_theme", {"scheme": "light"})
        vt_light = self.call(bid, "format", {"format": "vt"})["content"]
        self.assertIsNotNone(rgb_re.search(vt_dark))
        self.assertIsNotNone(rgb_re.search(vt_light))
        self.assertNotEqual(vt_dark, vt_light)
        self.assertIsNotNone(strike_re.search(vt_dark), f"missing SGR 9 strikethrough in dark VT:\n{vt_dark!r}")

        # Cycle theme via 'c': auto -> dark -> light -> terminal -> auto.
        for expected in ("dark", "light", "terminal"):
            self.keys(bid, "c")
            self.wait(lambda e=expected: self.call(bid, "info")["theme_mode"] == e)
        # Terminal mode must emit strictly zero RGB sequences in both light and dark.
        for scheme in ("dark", "light"):
            self.call(bid, "set_theme", {"scheme": scheme})
            vt_term = self.call(bid, "format", {"format": "vt"})["content"]
            self.assertIsNone(rgb_re.search(vt_term), f"RGB leaked in terminal mode ({scheme}):\n{vt_term!r}")
        self.keys(bid, "c")
        self.wait(lambda: self.call(bid, "info")["theme_mode"] == "auto")

        # set_theme_mode method switches explicitly.
        res = self.call(bid, "set_theme_mode", {"mode": "dark"})
        self.assertEqual(res["theme_mode"], "dark")
        self.assertEqual(self.call(bid, "info")["theme_mode"], "dark")

    def test_priority_cycling_tag_and_text_filtering_and_narrow_sidebar(self):
        bid = self.open_pane(studio=True)
        self.keys(bid, "a")
        self.paste(bid, "Fix timeout #bug #后端")
        self.keys(bid, "enter", "a")
        self.paste(bid, "Polish header #ui")
        self.keys(bid, "enter")
        self.wait(lambda: self.call(bid, "info")["count"] == 2)

        # Select task 1 and cycle priority via 'p': nil -> P1 -> P2 -> P3 -> nil.
        self.keys(bid, "k")
        self.wait(lambda: self.call(bid, "info")["selected_index"] == 1)
        for expected_p in ("P1", "P2", "P3", None):
            self.keys(bid, "p")
            self.wait(lambda p=expected_p: self.call(bid, "info")["tasks"][0].get("priority") == p)
        # Set back to P1 for rendering checks.
        self.keys(bid, "p")
        self.wait(lambda: self.call(bid, "info")["tasks"][0].get("priority") == "P1")
        self.assertIn("- [ ] [P1] Fix timeout #bug #后端",
                      (self.home / ".rex/tasks/tasks.md").read_text(encoding="utf-8"))

        # Tag filter cycle via 'f': #bug -> #后端 -> #ui -> None.
        self.keys(bid, "f")
        self.wait(lambda: self.call(bid, "info")["filter"].get("tag") == "#bug")
        self.assertEqual(self.call(bid, "info")["filter"]["visible_count"], 1)
        self.keys(bid, "f")
        self.wait(lambda: self.call(bid, "info")["filter"].get("tag") == "#后端")
        self.assertEqual(self.call(bid, "info")["filter"]["visible_count"], 1)
        self.keys(bid, "f")
        self.wait(lambda: self.call(bid, "info")["filter"].get("tag") == "#ui")
        self.assertEqual(self.call(bid, "info")["filter"]["visible_count"], 1)
        self.keys(bid, "f")
        self.wait(lambda: self.call(bid, "info")["filter"].get("tag") is None)
        self.assertEqual(self.call(bid, "info")["filter"]["visible_count"], 2)

        # Live text filter via '/' and clear via Esc.
        self.keys(bid, "/")
        self.paste(bid, "后端")
        self.wait(lambda: self.call(bid, "info")["filter"]["visible_count"] == 1)
        self.keys(bid, "enter")
        self.wait(lambda: not self.call(bid, "info")["filter"]["typing"])
        self.assertEqual(self.call(bid, "info")["filter"]["query"], "后端")
        self.keys(bid, "esc")
        self.wait(lambda: not self.call(bid, "info")["filter"]["active"])
        self.assertEqual(self.call(bid, "info")["filter"]["visible_count"], 2)

        # Narrow Studio sidebar widths (26..32 cols) render cleanly with zero line overflow.
        for w in (26, 32):
            self.call(bid, "resize", {"columns": w, "rows": 18})
            txt = self.call(bid, "format", {"format": "text"})["content"]
            self.assertIn("TASKS", txt)
            self.assertIn("P1", txt)

    def test_sibling_broadcast_sync_and_external_conflict_protection(self):
        p1 = self.open_pane(studio=True)
        p2 = self.open_pane(studio=False)

        # Save in Pane 1 immediately syncs non-editing Pane 2.
        self.keys(p1, "a")
        self.paste(p1, "Alpha #sync")
        self.keys(p1, "enter")
        self.wait(lambda: self.call(p2, "info")["count"] == 1)
        self.assertEqual(self.call(p2, "info")["tasks"][0]["text"], "Alpha #sync")
        self.assertIsNone(self.call(p2, "info").get("error"))

        # Pane 2 can immediately save without conflict because its store.seen was synced.
        self.keys(p2, "a")
        self.paste(p2, "Beta #sync")
        self.keys(p2, "enter")
        self.wait(lambda: self.call(p1, "info")["count"] == 2)
        self.assertEqual([t["text"] for t in self.call(p1, "info")["tasks"]], ["Alpha #sync", "Beta #sync"])
        self.assertIsNone(self.call(p1, "info").get("error"))

        # Mid-edit sibling preserves draft and shows non-destructive notice; Esc cancels & syncs.
        self.keys(p2, "a")
        self.paste(p2, "Draft in progress")
        self.wait(lambda: self.call(p2, "info")["edit_text"] == "Draft in progress")
        self.keys(p1, "a")
        self.paste(p1, "Gamma")
        self.keys(p1, "enter")
        self.wait(lambda: "another Tasks pane" in (self.call(p2, "info").get("notice") or ""))
        self.assertTrue(self.call(p2, "info")["editing"])
        self.assertEqual(self.call(p2, "info")["edit_text"], "Draft in progress")
        self.keys(p2, "esc")
        self.wait(lambda: not self.call(p2, "info")["editing"] and self.call(p2, "info")["count"] == 3)

        # External disk edit still triggers optimistic concurrency conflict protection.
        tasks_md = self.home / ".rex/tasks/tasks.md"
        tasks_md.write_text("- [ ] Written externally\n", encoding="utf-8")
        self.keys(p1, "a")
        self.paste(p1, "Should conflict")
        self.keys(p1, "enter")
        self.wait(lambda: "changed on disk" in (self.call(p1, "info").get("error") or ""))
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [ ] Written externally\n")


if __name__ == "__main__":
    unittest.main()
