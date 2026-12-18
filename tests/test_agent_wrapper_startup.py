"""Exercise both wrapper entrypoints with a PATH lookup and a symlinked bin."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class WrapperStartup(unittest.TestCase):
    def test_lookup_uses_shell_for_wrapper_directory(self):
        resources = Path(__file__).resolve().parents[1] / "Resources" / "bin"
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            link = home / "wrapper bin"
            link.symlink_to(resources, target_is_directory=True)
            real = home / "real bin"
            real.mkdir()
            spy = real / "dirname"
            spy.write_text('#!/bin/sh\necho "$1" >> "$HOME/calls"\nexec /usr/bin/dirname "$@"\n')
            spy.chmod(0o755)
            env = {"HOME": tmp, "PATH": f"{real}:/usr/bin:/bin"}
            for name in ("codex", "claude"):
                with self.subTest(name=name):
                    binary = real / name
                    binary.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n')
                    binary.chmod(0o755)
                    wrapper = link / f"cmux-{name}-wrapper"
                    for path in (wrapper, wrapper.relative_to(home)):
                        result = subprocess.run(
                            ["/bin/bash", str(path), "two words", "*"], env=env, cwd=home,
                            check=True, capture_output=True, text=True, timeout=10,
                        )
                        self.assertEqual(result.stdout, "two words\n*\n")
                        calls = home / "calls"
                        if calls.exists():
                            self.assertNotIn(str(path), calls.read_text().splitlines())


if __name__ == "__main__":
    unittest.main()
