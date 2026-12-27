"""Run the standalone notes store in a private Rex server with a disposable HOME."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


class NotesStore(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.home = home = Path(temp.name).resolve()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(("REX_", "XDG_"))}
        self.env["HOME"] = str(home)
        self.endpoint = "unix://" + str(home / "test.sock")
        shutil.copy(Path(__file__).resolve().parents[1] / "rexue_notes_store.lua", home)
        (home / "init.lua").touch()
        self.log = (home / "server.log").open("w+")
        self.addCleanup(self.log.close)
        self.server = None
        self.addCleanup(self.stop)
        self.start_server()
        self.directory = home / "notes ' $(touch unexpected) 配置"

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
            local notes = dofile(a.home .. "/rexue_notes_store.lua")
            local store = notes.open(a.dir)
            local function fails(value, err)
              assert(value == nil and type(err) == "string" and err ~= "", tostring(err))
            end
            local function test()
        """ + body + "\n end return { result = test() }"
        payload = dict(home=str(self.home), dir=str(self.directory), **args)
        return self.rex("do", "-e", script, "--args", json.dumps(payload))["result"]

    def test_plain_markdown_persistence_and_order(self):
        text = "# 同名 🐝\r\n\r\n- [x] café\n\t$(touch unexpected)\n"
        first = self.lua("return assert(store:save(nil, a.text))", text=text)
        path = self.directory / (first["id"] + ".md")
        self.assertEqual(path.read_bytes(), text.encode())
        self.assertEqual(path.stat().st_mode & 0o077, 0)
        self.assertAlmostEqual(first["updated"], path.stat().st_mtime, places=5)
        second = self.lua("return assert(store:save(nil, a.text))", text=text)
        self.assertNotEqual(first["id"], second["id"])
        (self.directory / ".note-interrupted").write_text("partial draft")
        (self.directory / "readme.md").write_text("unrelated")
        self.stop()
        self.start_server()
        self.assertEqual(self.lua("return assert(store:list())"), [second, first])
        before = self.home / "before"
        os.link(path, before)
        edit = self.lua("return assert(store:save(a.id, '# Renamed'))", id=first["id"])
        self.assertEqual(edit["id"], first["id"])
        self.assertEqual(before.read_bytes(), text.encode())
        self.assertEqual(path.read_bytes(), b"# Renamed")
        self.assertEqual(self.lua("return assert(store:list())"), [edit, second])
        self.assertTrue(self.lua("return assert(store:delete(a.id))", id=first["id"]))
        self.assertFalse(path.exists())
        self.assertEqual(self.lua("return assert(store:list())"), [second])
        self.assertFalse((self.home / "unexpected").exists())

    def test_default_and_stale_editors(self):
        self.assertTrue(self.lua("""
            assert(notes.default_dir() == a.home .. "/.rex/notes")
            local one, two = notes.open(), notes.open(notes.default_dir())
            assert(#assert(one:list()) == 0)
            local id = assert(one:save(nil, "")).id
            assert(assert(two:list())[1].text == "")
            assert(two:save(id, "newer"))
            fails(one:save(id, "stale"))
            fails(one:delete(id))
            assert(assert(one:list())[1].text == "newer")
            assert(one:delete(id))
            fails(two:save(id, "resurrect"))
            fails(two:delete(id))
            return #assert(two:list()) == 0
        """))

    def test_equal_timestamps_and_interrupted_commit(self):
        notes = [self.lua("return assert(store:save(nil, a.text))", text=text) for text in ("one", "two")]
        for note in notes:
            path = self.directory / (note["id"] + ".md")
            os.utime(path, (1000, 1000))
        ordered = self.lua("return assert(store:list())")
        self.assertEqual([n["id"] for n in ordered], sorted(n["id"] for n in notes))
        lock = self.directory / ("." + notes[0]["id"] + ".lock")
        lock.mkdir()
        self.assertEqual(self.lua("fails(store:save(a.id, 'busy')) return assert(store:list())",
                                  id=notes[0]["id"]), ordered)
        lock.rmdir()
        self.assertTrue(self.lua("return assert(store:delete(a.id))", id=notes[0]["id"]))

    def test_force_list_bypasses_same_size_and_mtime_ns_cache(self):
        self.assertTrue(self.lua("""
            local rec = assert(store:save(nil, "old"))
            assert(assert(store:list())[1].text == "old")
            local path = a.dir .. "/" .. rec.id .. ".md"
            local py = [[
import os, sys
p = sys.argv[1]
st = os.stat(p)
with open(p, "w") as f:
    f.write("new")
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
]]
            assert(rex.exec({ "python3", "-c", py, path }).ok)
            -- Cached list sees old; forced list sees new and updates conflict baseline.
            assert(assert(store:list())[1].text == "old")
            assert(assert(store:list({ force = true }))[1].text == "new")
            assert(assert(store:save(rec.id, "new!")).text == "new!")
            return true
        """))

    def test_stale_after_failed_refresh_and_colliding_id(self):
        self.assertTrue(self.lua("""
            local id = assert(store:save(nil, "original")).id
            local exec = rex.exec
            rex.exec = function()
              return {ok = true, stdout = a.dir .. "/." .. id .. string.char(10), stderr = ""}
            end
            fails(store:save(nil, "collision"))
            rex.exec = exec
            assert(assert(store:list())[1].text == "original")
            local path = a.dir .. "/" .. id .. ".md"
            assert(rex.fs.write(path, string.char(255)))
            fails(store:list())
            assert(rex.fs.write(path, "external"))
            fails(store:save(id, "stale"))
            fails(store:delete(id))
            return assert(store:list())[1].text == "external"
        """))

    def test_another_writer_between_check_and_rename(self):
        self.assertTrue(self.lua("""
            local id = assert(store:save(nil, "original")).id
            local other = notes.open(a.dir)
            assert(other:list())
            local rename = os.rename
            local contended = false
            os.rename = function(temp, path)
              os.rename = rename
              fails(other:save(id, "overlap"))
              fails(other:delete(id))
              contended = true
              return rename(temp, path)
            end
            assert(store:save(id, "winner"))
            assert(contended and assert(other:list())[1].text == "winner")
            return assert(other:save(id, "retry")).text == "retry"
        """))

    def test_failed_writes_preserve_original_and_allow_retry(self):
        self.assertTrue(self.lua("""
            local id = assert(store:save(nil, "original")).id
            local write, rename, remove = rex.fs.write, os.rename, os.remove
            rex.fs.write = function(path) return write(path, "short") end
            fails(store:save(id, "truncated"))
            rex.fs.write = function() error("disk full") end
            fails(store:save(nil, "lost"))
            rex.fs.write = write
            os.rename = function() return nil, "rename failed" end
            fails(store:save(id, "lost"))
            os.rename = rename
            os.remove = function(path)
              if path:match("%.md$") then return nil, "delete failed" end
              return remove(path)
            end
            fails(store:delete(id))
            os.remove = remove
            assert(assert(store:list())[1].text == "original")
            return assert(store:save(id, "recovered")).text == "recovered"
        """))
        self.assertEqual(len(list(self.directory.iterdir())), 1)

    def test_invalid_paths_ids_links_and_contents(self):
        outside = self.home / "victim.md"
        outside.write_text("safe")
        self.directory.symlink_to(self.home)
        self.assertTrue(self.lua("""
            fails(store:list())
            fails(store:save(nil, "lost"))
            fails(notes.open(a.dir .. "/child"):list())
            fails(notes.open(a.home .. "/victim.md"):list())
            fails(notes.open(a.home .. "/unused/../folder"):list())
            fails(notes.open(false):list())
            return true
        """))
        self.assertFalse((self.home / "unused").exists())
        self.assertFalse((self.home / "child").exists())
        self.directory.unlink()
        note = self.lua("return assert(store:save(nil, 'original'))")
        path = self.directory / (note["id"] + ".md")
        path.unlink()
        path.symlink_to(outside)
        self.assertTrue(self.lua("""
            for _, id in ipairs({ "../victim", "", "readme", 1, a.id }) do
              fails(store:save(id, "lost"))
              fails(store:delete(id))
            end
            fails(store:list())
            fails(store:save(nil, string.char(255)))
            fails(store:save(nil, nil))
            return true
        """, id=note["id"]))
        self.assertTrue(path.is_symlink())
        self.assertEqual(outside.read_text(), "safe")
        path.unlink()
        path.write_bytes(b"\xff")
        self.assertTrue(self.lua("fails(store:list()) fails(store:save(a.id, 'lost')) return true", id=note["id"]))
        self.assertEqual(path.read_bytes(), b"\xff")


if __name__ == "__main__":
    unittest.main()
