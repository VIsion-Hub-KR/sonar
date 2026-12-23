"""Finding Codex / Claude Code on other Macs. Run: python3 -m unittest test_ai_tools"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent
LOCATIONS = [".local/bin", ".claude/local", ".npm-global/bin", ".volta/bin", ".bun/bin", "Library/pnpm", ".local/share/mise/shims",
             ".asdf/shims", ".nvm/versions/node/v22.14.0/bin", ".local/share/fnm/node-versions/v22.14.0/installation/bin",
             "Library/Application Support/fnm/node-versions/v22.14.0/installation/bin"]


def run(home, code):
    # The short PATH is what an app opened from Finder gets.
    return subprocess.run([sys.executable, "-B", "-c", "import ai_bridge as a\n" + code], cwd=ROOT, capture_output=True, text=True, timeout=30,
                          env={"HOME": str(home), "SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"})


def tool(folder, body="echo ok"):
    folder.mkdir(parents=True, exist_ok=True)
    path = folder/"claude"
    path.write_text("#!/bin/sh\n" + body + "\n"); path.chmod(0o755)
    return path


class ToolTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(); self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()

    @unittest.skipIf(any(os.path.exists(p + "/claude") for p in ("/opt/homebrew/bin", "/usr/local/bin")), "system-wide claude is found first")
    def test_known_locations(self):
        for index, location in enumerate(LOCATIONS):
            with self.subTest(location):
                home = self.home/str(index); path = tool(home/location)
                result = run(home, "p = a.executable('claude'); print(p); print(a.environment(p)['PATH'])")
                found, path_value = result.stdout.splitlines()
                self.assertEqual(found, str(path)); self.assertTrue(path_value.startswith(str(path.parent) + ":"))

    @unittest.skipIf(any(os.path.exists(p + "/claude") for p in ("/opt/homebrew/bin", "/usr/local/bin")), "system-wide claude is found first")
    def test_location_known_only_to_the_shell(self):
        path = tool(self.home/"my tools"); (self.home/".zshrc").write_text('echo hello\nexport PATH="$HOME/my tools:$PATH"\n')
        self.assertEqual(run(self.home, "print(a.executable('claude'))").stdout.strip(), str(path))

    def test_newest_node_first(self):
        for version in ("v9.0.0", "v22.14.0"):
            tool(self.home/".nvm/versions/node"/version/"bin")
        path = run(self.home, "print(a.tool_path())").stdout
        self.assertLess(path.index("v22.14.0"), path.index("v9.0.0"))

    def test_old_version_message(self):
        tool(self.home/".local/bin", "echo '2.1.160 (Claude Code)'")
        code = "print(a.outdated('claude', \"error: unknown option '--safe-mode'\")); print(repr(a.outdated('claude', 'usage limit reached')))"
        self.assertEqual(run(self.home, code).stdout.splitlines(), ["Claude Code 2.1.160 버전이 오래됐습니다. 최신 버전으로 업데이트해 주세요.", "''"])


if __name__ == "__main__":
    unittest.main()
