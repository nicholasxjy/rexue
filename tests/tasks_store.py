"""Run the standalone tasks store in a private Rex server with a disposable HOME."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


class TasksStore(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.home = home = Path(temp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "XDG_"))}
        self.env["HOME"] = str(home)
        self.endpoint = "unix://" + str(home / "test.sock")
        shutil.copy(Path(__file__).resolve().parents[1] / "rexue_tasks_store.lua", home)
        (home / "init.lua").touch()
        self.log = (home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = None
        self.addCleanup(self.stop)
        self.start_server()
        self.directory = home / "tasks ' $(touch unexpected) 配置"

    def start_server(self):
        home = self.home
        self.server = subprocess.Popen([
            "rex", "server", "run", "--listen", self.endpoint, "--restore=false",
            "--config", home / "init.lua", "--state-dir", home / "state",
        ], cwd=home, env=self.env, stdout=self.log, stderr=self.log)
        for _ in range(160):
            if (home / "test.sock").exists():
                self.assertEqual(self.rex("whoami")["pid"], self.server.pid)
                return
            if self.server.poll() is not None:
                break
            time.sleep(0.05)
        self.log.seek(0)
        self.fail(self.log.read()[-1200:])

    def stop(self):
        if self.server is not None and self.server.poll() is None:
            self.server.terminate()
            self.server.wait(timeout=5)

    def rex(self, *args):
        p = subprocess.run(["rex", "-S", self.endpoint, "--autostart=false", *args, "--json"],
                           env=self.env, cwd=self.home, capture_output=True, text=True, timeout=15)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def lua(self, body, **args):
        script = """
            local a = rex.args
            assert(rex.fs.home_dir() == a.home)
            local tasks_store = dofile(a.home .. "/rexue_tasks_store.lua")
            local store = tasks_store.open(a.dir)
            local function fails(value, err)
              assert(value == nil and type(err) == "string" and err ~= "", tostring(err))
              return err
            end
            local function eq_tasks(got, want)
              assert(#got == #want, "task count mismatch: " .. #got .. " vs " .. #want)
              for i = 1, #want do
                assert(got[i].text == want[i].text and got[i].done == want[i].done,
                  "task " .. i .. " mismatch: " .. tostring(got[i].text) .. " / " .. tostring(got[i].done))
              end
            end
            local function test()
        """ + body + "\n end return { result = test() }"
        payload = dict(home=str(self.home), dir=str(self.directory), **args)
        return self.rex("do", "-e", script, "--args", json.dumps(payload))["result"]

    def test_missing_dir_and_file_first_load_creates_nothing(self):
        res = self.lua("""
            assert(tasks_store.default_dir() == a.home .. "/.rex/tasks")
            local default_store = tasks_store.open()
            local items, err = default_store:load()
            assert(items ~= nil and err == nil and #items == 0)
            local custom_items, custom_err = store:load()
            assert(custom_items ~= nil and custom_err == nil and #custom_items == 0)
            return true
        """)
        self.assertTrue(res)
        self.assertFalse((self.home / ".rex").exists())
        self.assertFalse(self.directory.exists())

        # Existing empty directory without tasks.md also returns [] and creates nothing.
        self.directory.mkdir()
        self.assertTrue(self.lua("local t = assert(store:load()) return type(t) == 'table' and #t == 0 and next(t) == nil"))
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_crud_reorder_unicode_roundtrip_and_restart(self):
        tasks_md = self.directory / "tasks.md"
        result = self.lua("""
            assert(#assert(store:load()) == 0)
            local list = {
              { text = "Write 报告 👨‍👩‍👧‍👦 café", done = false },
              { text = "Ship $(touch unexpected) v2", done = false },
              { text = "Review PR #42", done = true },
            }
            assert(store:save(list))
            eq_tasks(assert(store:load()), list)

            -- Edit, toggle, reorder, delete
            list[1].text = "Update 报告 👩🏽‍💻 résumé"
            list[2].done = true
            list[1], list[3] = list[3], list[1]
            table.remove(list, 2)
            assert(store:save(list))
            return list
        """)
        self.assertEqual(result, [
            {"text": "Review PR #42", "done": True},
            {"text": "Update 报告 👩🏽‍💻 résumé", "done": False},
        ])
        self.assertEqual(
            tasks_md.read_bytes(),
            "- [x] Review PR #42\n- [ ] Update 报告 👩🏽‍💻 résumé\n".encode("utf-8"),
        )
        self.assertEqual(tasks_md.stat().st_mode & 0o077, 0)
        self.assertFalse((self.home / "unexpected").exists())

        # Restart private server and confirm persistence.
        self.stop()
        self.start_server()
        self.assertEqual(self.lua("return assert(store:load())"), result)

        # Delete all tasks.
        self.assertTrue(self.lua("assert(store:load()) assert(store:save({})) return true"))
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "")
        self.assertTrue(self.lua("local t = assert(store:load()) return type(t) == 'table' and #t == 0 and next(t) == nil"))

    def test_preamble_epilogue_and_zero_task_prose(self):
        self.directory.mkdir()
        tasks_md = self.directory / "tasks.md"
        original = (
            "# Global Tasks\n"
            "\n"
            "Intro prose kept verbatim.\n"
            "\n"
            "- [ ] First task\n"
            "\n"
            "- [X] Second task\n"
            "\n"
            "## Footer\n"
            "Trailing note without newline"
        )
        tasks_md.write_text(original, encoding="utf-8")
        loaded = self.lua("""
            local items = assert(store:load())
            eq_tasks(items, {
              { text = "First task", done = false },
              { text = "Second task", done = true },
            })
            items[1].done = true
            table.insert(items, { text = "Third", done = false })
            assert(store:save(items))
            return items
        """)
        self.assertEqual(len(loaded), 3)
        expected = (
            "# Global Tasks\n"
            "\n"
            "Intro prose kept verbatim.\n"
            "\n"
            "- [x] First task\n"
            "- [x] Second task\n"
            "- [ ] Third\n"
            "\n"
            "## Footer\n"
            "Trailing note without newline"
        )
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), expected)

        # 0-task file with prose (no trailing newline).
        prose_only = "# Scratchpad\nJust notes, no checklist yet"
        tasks_md.write_text(prose_only, encoding="utf-8")
        self.assertTrue(self.lua("local t = assert(store:load()) return type(t) == 'table' and #t == 0 and next(t) == nil"))
        self.assertTrue(self.lua("assert(store:load()) assert(store:save({})) return true"))
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), prose_only)
        self.assertTrue(self.lua(
            "assert(store:load()) assert(store:save({ { text = 'Added', done = false } })) return true"
        ))
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), prose_only + "\n- [ ] Added\n")

    def test_interleaved_non_task_line_errors_without_corrupting(self):
        self.directory.mkdir()
        tasks_md = self.directory / "tasks.md"
        content = (
            "# Header\n"
            "- [ ] Alpha\n"
            "Some user prose sandwiched between tasks\n"
            "- [x] Beta\n"
        )
        tasks_md.write_bytes(content.encode("utf-8"))
        err = self.lua("""
            return fails(store:load())
        """)
        self.assertEqual(err, "Unsupported non-task line 3 in tasks.md")
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), content)

        # Failed load must not clobber a previously loaded baseline either.
        valid = "- [ ] Keep me\n"
        tasks_md.write_text(valid, encoding="utf-8")
        err_after = self.lua("""
            local items = assert(store:load())
            eq_tasks(items, { { text = "Keep me", done = false } })
            assert(rex.fs.write(a.dir .. "/tasks.md", "- [ ] A\\nmiddle prose\\n- [x] B\\n"))
            local e = fails(store:load())
            fails(store:save({ { text = "Must not overwrite", done = false } }))
            return e
        """)
        self.assertEqual(err_after, "Unsupported non-task line 2 in tasks.md")
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [ ] A\nmiddle prose\n- [x] B\n")

    def test_special_char_quote_cjk_directory_no_shell_injection(self):
        payload = self.home / "tasks ' \" `id` $(touch injected) ; echo hi 任务"
        res = self.lua("""
            local s = tasks_store.open(a.special)
            assert(#assert(s:load()) == 0)
            assert(s:save({ { text = "safe ' $(touch injected2)", done = false } }))
            local items = assert(s:load())
            eq_tasks(items, { { text = "safe ' $(touch injected2)", done = false } })
            return true
        """, special=str(payload))
        self.assertTrue(res)
        self.assertTrue((payload / "tasks.md").is_file())
        self.assertFalse((self.home / "injected").exists())
        self.assertFalse((self.home / "injected2").exists())
        self.assertEqual(list(payload.iterdir()), [payload / "tasks.md"])

    def test_external_modify_create_delete_conflicts(self):
        tasks_md = self.directory / "tasks.md"

        # 1. External create when store loaded missing file.
        self.lua("""
            assert(#assert(store:load()) == 0)
            return true
        """)
        err_create = self.lua("""
            assert(#assert(store:load()) == 0)
            assert(rex.fs.mkdir(a.dir))
            assert(rex.fs.write(a.dir .. "/tasks.md", "- [ ] created externally\\n"))
            return fails(store:save({ { text = "ours", done = false } }))
        """)
        self.assertEqual(err_create, "Tasks changed on disk. Press r to reload.")
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [ ] created externally\n")

        # 2. External modify after load.
        err_modify = self.lua("""
            local items = assert(store:load())
            eq_tasks(items, { { text = "created externally", done = false } })
            assert(rex.fs.write(a.dir .. "/tasks.md", "- [x] modified externally\\n"))
            return fails(store:save({ { text = "stale overwrite", done = false } }))
        """)
        self.assertEqual(err_modify, "Tasks changed on disk. Press r to reload.")
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [x] modified externally\n")

        # 3. External delete after load.
        err_delete = self.lua("""
            assert(store:load())
            assert(os.remove(a.dir .. "/tasks.md"))
            return fails(store:save({ { text = "resurrect", done = false } }))
        """)
        self.assertEqual(err_delete, "Tasks changed on disk. Press r to reload.")
        self.assertFalse(tasks_md.exists())

        # 4. Save without load when file already exists refuses to overwrite.
        tasks_md.write_text("- [ ] untouched\n", encoding="utf-8")
        err_unloaded = self.lua("return fails(store:save({ { text = 'blind', done = false } }))")
        self.assertEqual(err_unloaded, "Tasks changed on disk. Press r to reload.")
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [ ] untouched\n")

        # 5. Concurrent writer between check and rename.
        self.assertTrue(self.lua("""
            local other = tasks_store.open(a.dir)
            assert(store:load())
            assert(other:load())
            local orig_rename = os.rename
            local contended = false
            os.rename = function(temp, path)
              os.rename = orig_rename
              local err = fails(other:save({ { text = "loser", done = false } }))
              assert(err:find("Cannot lock tasks", 1, true), err)
              contended = true
              return orig_rename(temp, path)
            end
            assert(store:save({ { text = "winner", done = true } }))
            assert(contended)
            local refreshed = assert(other:load())
            eq_tasks(refreshed, { { text = "winner", done = true } })
            return true
        """))

    def test_lock_contention_and_failed_writes_preserve_file(self):
        self.lua("""
            assert(#assert(store:load()) == 0)
            assert(store:save({ { text = "original", done = false } }))
            return true
        """)
        tasks_md = self.directory / "tasks.md"
        lock = self.directory / ".tasks.lock"
        lock.mkdir()
        err = self.lua("""
            assert(store:load())
            return fails(store:save({ { text = "blocked", done = false } }))
        """)
        self.assertIn("Cannot lock tasks", err)
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [ ] original\n")
        self.assertTrue(lock.is_dir())
        lock.rmdir()

        # Short write and failed rename clean up draft/lock and preserve original.
        self.assertTrue(self.lua("""
            assert(store:load())
            local orig_write, orig_rename = rex.fs.write, os.rename
            rex.fs.write = function(path) return orig_write(path, "x") end
            fails(store:save({ { text = "truncated", done = false } }))
            rex.fs.write = orig_write
            os.rename = function() return nil, "rename failed" end
            fails(store:save({ { text = "lost", done = false } }))
            os.rename = orig_rename
            eq_tasks(assert(store:load()), { { text = "original", done = false } })
            assert(store:save({ { text = "recovered", done = true } }))
            return true
        """))
        self.assertEqual(tasks_md.read_text(encoding="utf-8"), "- [x] recovered\n")
        self.assertEqual(list(self.directory.iterdir()), [tasks_md])

    def test_validation_invalid_utf8_newline_control_and_empty(self):
        self.assertTrue(self.lua("""
            assert(#assert(store:load()) == 0)
            fails(store:save({ { text = "", done = false } }))
            fails(store:save({ { text = "   \\t  ", done = false } }))
            fails(store:save({ { text = "line1\\nline2", done = false } }))
            fails(store:save({ { text = "line1\\rline2", done = false } }))
            fails(store:save({ { text = "tab\\there", done = false } }))
            fails(store:save({ { text = "nul" .. string.char(0) .. "byte", done = false } }))
            fails(store:save({ { text = "bell" .. string.char(7), done = false } }))
            fails(store:save({ { text = "del" .. string.char(127), done = false } }))
            fails(store:save({ { text = "c1" .. string.char(194, 128), done = false } }))
            fails(store:save({ { text = "c1end" .. string.char(194, 159), done = false } }))
            fails(store:save({ { text = string.char(255), done = false } }))
            fails(store:save({ { text = 123, done = false } }))
            fails(store:save({ { text = "ok", done = "yes" } }))
            fails(store:save({ "not a table" }))
            return true
        """))
        self.assertFalse(self.directory.exists())

        # On-disk invalid UTF-8 and control char in task line rejected on load.
        self.directory.mkdir()
        tasks_md = self.directory / "tasks.md"
        tasks_md.write_bytes(b"\xff\xfe")
        self.lua("fails(store:load()) return true")
        self.assertEqual(tasks_md.read_bytes(), b"\xff\xfe")

        tasks_md.write_bytes(b"- [ ] bad\x07task\n")
        self.lua("fails(store:load()) return true")

    def test_sanitize_text(self):
        self.assertTrue(self.lua("""
            local s = tasks_store.sanitize_text
            assert(assert(s("a\\r\\nb\\rc\\nd\\te  f")) == "a b c d e  f")
            assert(assert(s("  keep  spaces  ")) == "  keep  spaces  ")
            assert(assert(s("中文\\t👨‍👩‍👧‍👦\\r\\ncafé")) == "中文 👨‍👩‍👧‍👦 café")
            assert(assert(s("")) == "")
            fails(s(nil))
            fails(s(42))
            fails(s({}))
            fails(s(string.char(255)))
            fails(s("a" .. string.char(0) .. "b"))
            fails(s("a" .. string.char(1) .. "b"))
            fails(s("a" .. string.char(8) .. "b"))
            fails(s("a" .. string.char(11) .. "b"))
            fails(s("a" .. string.char(12) .. "b"))
            fails(s("a" .. string.char(14) .. "b"))
            fails(s("a" .. string.char(31) .. "b"))
            fails(s("a" .. string.char(127) .. "b"))
            fails(s("a" .. string.char(194, 128) .. "b"))
            fails(s("a" .. string.char(194, 159) .. "b"))
            return true
        """))

    def test_symlink_redirect_and_bad_paths_rejected(self):
        outside = self.home / "outside.md"
        outside.write_text("- [ ] safe\n", encoding="utf-8")

        # Directory symlink.
        self.directory.symlink_to(self.home)
        self.assertTrue(self.lua("""
            fails(store:load())
            fails(store:save({ { text = "evil", done = false } }))
            fails(tasks_store.open(a.dir .. "/child"):load())
            fails(tasks_store.open(a.dir .. "/child"):save({ { text = "evil", done = false } }))
            fails(tasks_store.open(a.home .. "/outside.md"):load())
            fails(tasks_store.open(a.home .. "/unused/../folder"):load())
            fails(tasks_store.open(a.home .. "//double"):load())
            fails(tasks_store.open(false):load())
            return true
        """))
        self.assertFalse((self.home / "child").exists())
        self.assertFalse((self.home / "unused").exists())
        self.directory.unlink()

        # Dangling directory symlink.
        self.directory.symlink_to(self.home / "does-not-exist")
        self.assertTrue(self.lua("""
            fails(store:load())
            fails(store:save({ { text = "evil", done = false } }))
            return true
        """))
        self.directory.unlink()

        # Symlinked tasks.md.
        self.directory.mkdir()
        tasks_md = self.directory / "tasks.md"
        tasks_md.symlink_to(outside)
        self.assertTrue(self.lua("""
            fails(store:load())
            fails(store:save({ { text = "evil", done = false } }))
            return true
        """))
        self.assertTrue(tasks_md.is_symlink())
        self.assertEqual(outside.read_text(encoding="utf-8"), "- [ ] safe\n")

        # Dangling symlinked tasks.md.
        tasks_md.unlink()
        tasks_md.symlink_to(self.home / "missing.md")
        self.assertTrue(self.lua("""
            fails(store:load())
            fails(store:save({ { text = "evil", done = false } }))
            return true
        """))
        self.assertTrue(tasks_md.is_symlink())
        self.assertFalse((self.home / "missing.md").exists())

    def test_priority_and_tags_roundtrip_and_plain_compat(self):
        tasks_md = self.directory / "tasks.md"
        res = self.lua("""
            -- Priority helpers
            assert(tasks_store.normalize_priority("p1") == "P1")
            assert(tasks_store.normalize_priority("[p2]") == "P2")
            assert(tasks_store.normalize_priority(" [P3] ") == "P3")
            assert(tasks_store.normalize_priority("P4") == nil)
            assert(tasks_store.normalize_priority("") == nil)
            assert(tasks_store.normalize_priority(nil) == nil)

            assert(tasks_store.next_priority(nil) == "P1")
            assert(tasks_store.next_priority("P1") == "P2")
            assert(tasks_store.next_priority("p2") == "P3")
            assert(tasks_store.next_priority("P3") == nil)

            -- Priority cycling preserves text and UTF-8 #tags
            local t0 = "Fix auth timeout #bug #后端"
            local t1, p1 = tasks_store.cycle_priority(t0)
            assert(t1 == "[P1] Fix auth timeout #bug #后端" and p1 == "P1")
            local t2, p2 = tasks_store.cycle_priority(t1)
            assert(t2 == "[P2] Fix auth timeout #bug #后端" and p2 == "P2")
            local t3, p3 = tasks_store.cycle_priority(t2)
            assert(t3 == "[P3] Fix auth timeout #bug #后端" and p3 == "P3")
            local t4, p4 = tasks_store.cycle_priority(t3)
            assert(t4 == t0 and p4 == nil)

            -- Tag extraction handles UTF-8, punctuation, dedup, ignores ##headings
            local meta = tasks_store.parse_meta("[p1] Ship (#ui), #后端 #ui ##ignored #v2-api.")
            assert(meta.priority == "P1")
            assert(meta.body == "Ship (#ui), #后端 #ui ##ignored #v2-api.")
            assert(#meta.tags == 3 and meta.tags[1] == "#ui" and meta.tags[2] == "#后端" and meta.tags[3] == "#v2-api")

            -- Plain task format_task leaves text untouched
            assert(tasks_store.format_task("Plain task", nil) == "Plain task")
            assert(tasks_store.format_task("Plain task", "p2", { "ui", "#后端" }) == "[P2] Plain task #ui #后端")

            -- Round-trip save & load with canonicalized priority and untouched plain tasks
            assert(#assert(store:load()) == 0)
            assert(store:save({
              { text = "Plain untouched task", done = false },
              { text = "[p1] Urgent fix #bug #后端", done = false },
              { text = "Design review #ui", done = true, priority = "p2" },
            }))
            local loaded = assert(store:load())
            assert(#loaded == 3)
            assert(loaded[1].text == "Plain untouched task" and loaded[1].done == false)
            assert(loaded[2].text == "[P1] Urgent fix #bug #后端" and loaded[2].done == false)
            assert(loaded[3].text == "[P2] Design review #ui" and loaded[3].done == true)

            local m1 = tasks_store.parse_meta(loaded[1].text)
            assert(m1.priority == nil and #m1.tags == 0)
            local m2 = tasks_store.parse_meta(loaded[2].text)
            assert(m2.priority == "P1" and #m2.tags == 2 and m2.tags[1] == "#bug" and m2.tags[2] == "#后端")
            local m3 = tasks_store.parse_meta(loaded[3].text)
            assert(m3.priority == "P2" and #m3.tags == 1 and m3.tags[1] == "#ui")

            -- sync_from synchronizes seen baseline for sibling panes
            local sibling = tasks_store.open(a.dir)
            assert(sibling:sync_from(store))
            assert(sibling:save({
              { text = "Plain untouched task", done = false },
              { text = "[P1] Urgent fix #bug #后端", done = false },
              { text = "[P2] Design review #ui", done = true },
              { text = "Added by sibling #sync", done = false },
            }))
            return true
        """)
        self.assertTrue(res)
        self.assertEqual(
            tasks_md.read_text(encoding="utf-8"),
            "- [ ] Plain untouched task\n"
            "- [ ] [P1] Urgent fix #bug #后端\n"
            "- [x] [P2] Design review #ui\n"
            "- [ ] Added by sibling #sync\n",
        )


if __name__ == "__main__":
    unittest.main()
