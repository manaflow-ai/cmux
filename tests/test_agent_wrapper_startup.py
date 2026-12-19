"""Exercise both wrapper entrypoints with a PATH lookup and a symlinked bin."""
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest


class WrapperStartup(unittest.TestCase):
    @unittest.skipUnless(Path("/bin/zsh").exists(), "spool requires zsh")
    def test_claude_hook_transport(self):
        wrapper = Path(__file__).resolve().parents[1] / "Resources/bin/cmux-claude-wrapper"
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            home = Path(tmp)
            endpoint = home / "socket"
            with socket.socket(socket.AF_UNIX) as sock:
                sock.bind(str(endpoint))
            # Use the wrapper's byte-identical bundled settings fixture.
            start = "cmux_claude_build_standard_hook_settings() {"
            body = wrapper.read_text().split(start, 1)[1].split("\n}", 1)[0]
            generator = start + body + "\n}\ncmux_claude_build_standard_hook_settings\n"
            generator += 'printf %s "$cmux_claude_standard_hook_settings_value"'
            (home / "settings").write_bytes(subprocess.check_output(["/bin/bash", "-c", generator]))
            for name, body in {
                "cmux": 'if [ "$3" = inject-settings ]; then cat "$HOME/settings"; fi',
                "uuidgen": "echo AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
                "claude": 'printf "%s:%s:%s" "$CMUX_CLAUDE_HEADLESS" "${CMUX_CLAUDE_HOOK_SPOOL_DIR:+spool}" "$*"',
            }.items():
                exe = home / name
                exe.write_text("#!/bin/sh\n" + body + "\n")
                exe.chmod(0o755)
            env = dict(HOME=tmp, TMPDIR=tmp, OSTYPE="darwin", PATH=f"{tmp}:/usr/bin:/bin",
                       CMUX_SOCKET_PATH=str(endpoint), CMUX_SURFACE_ID="s", CMUX_WORKSPACE_ID="w",
                       CMUX_CLAUDE_HOOK_SPOOL_DIR="/inherited")
            for args, mode, prefix in [
                (["-p", "hello"], "", "1::"),
                (["--print", "hello"], "spool", "1:spool:"),
                (["hello"], "cli", "0::"),
                (["hello"], "", "0:spool:"),
            ]:
                with self.subTest(args=args, mode=mode):
                    result = subprocess.run(
                        ["/bin/bash", str(wrapper), *args], cwd=tmp,
                        env=dict(env, CMUX_CLAUDE_HOOK_TRANSPORT=mode),
                        capture_output=True, text=True, timeout=15, check=True,
                    )
                    self.assertIn("--settings", result.stdout)
                    self.assertTrue(result.stdout.startswith(prefix), result.stdout)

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
