"""Check the optional shell entries from inside private Rex terminals."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

EXAMPLES = Path(__file__).resolve().parents[1] / "examples"
SHELLS = [
    (("bash", "--noprofile", "--norc", "-uc"), "source ./rex-notes.sh"),
    (("zsh", "-fuc"), "source ./rex-notes.sh"),
    (("nu", "--no-config-file", "--no-history", "-c"), "source ./rex-notes.nu"),
]


class NotesCLI(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        socket = self.home / "test.sock"
        endpoint = "unix://" + str(socket)
        self.env = dict(PATH=os.environ["PATH"], HOME=str(self.home), REX_SERVER=endpoint)
        for entry in ("rex-notes.sh", "rex-notes.nu"):
            shutil.copy(EXAMPLES / entry, self.home)
        config = self.home / "init.lua"
        # Echo the invocation context without requiring a client or a Notes pane.
        config.write_text('''
rex.action{ name = "rexue_notes", title = "Notes", run = function(ctx, args)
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
                script = (source + "; rex notes; rex notes --origin cli; rex do rexue_notes; "
                          "rex notes --origin cli 'name=two words * $(echo unsafe)'; rex version")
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


if __name__ == "__main__":
    unittest.main()
