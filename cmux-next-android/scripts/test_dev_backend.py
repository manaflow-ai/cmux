"""Development origin validation and private sandbox handoff with no network or device."""
import hashlib
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import dev_backend as backend
from dev_device import Problem


class BackendTests(unittest.TestCase):
    def test_shared_allowlist_and_swift_preview_range(self):
        dev = "https://cmux-api-development.debussy.workers.dev"
        self.assertEqual(backend.resolve("dev", "sample"), dev)
        self.assertEqual(backend.resolve("default", "sample"), "")
        for n in (1, 20, 4294967295):
            self.assertEqual(backend.allowed(f"preview-{n}"), f"https://cmux-api-preview-{n}.debussy.workers.dev")
        for origin in ("https://api.s0.wdev.cmux.dev", "https://api.s007.wdev.cmux.dev",
                       "https://build.tail137216.ts.net:4567"):
            self.assertEqual(backend.allowed(origin.upper() + "/"), origin)

    def test_rejects_untrusted_origins_without_echoing_input(self):
        for item in ("preview-0", "preview-4294967296", "https://cmux-api-preview-4294967296.debussy.workers.dev",
                     "https://user@api.s1.wdev.cmux.dev", "https://api.s9999.wdev.cmux.dev", "https://api.s2.wdev.cmux.dev?",
                     "https://build.tail137216.ts.net:0", "https://build.tail137216.ts.net/#", "https://build.tail999.ts.net",
                     "https://host.build.tail137216.ts.net", "https://build.tail137216.ts.net/a", "https://build.tail137216.ts.net\n",
                     "dev\n", "https://api.s1.wdev.cmux.dev:443", "https://api.s1.wdev.cmux.dev//", "https://unknown.example"):
            with self.subTest(item=item), self.assertRaises(Problem) as fail:
                backend.allowed(item)
            self.assertNotIn(item, str(fail.exception))

    def test_only_explicit_stack_start_does_work(self):
        with patch.object(backend, "_stack", return_value="https://api.s4.wdev.cmux.dev") as stack:
            for name in ("dev", "default", "preview-12"):
                with self.assertRaises(Problem):
                    backend.resolve(name, "test", start=True)
            stack.assert_not_called()
            backend.resolve("tag-stack-public", "test")
            stack.assert_called_once_with("url", "test", public=True)
            stack.reset_mock()
            backend.resolve("tag-stack", "test", start=True)
            self.assertEqual([c.args for c in stack.call_args_list], [("up", "test"), ("url", "test")])

    def test_private_atomic_write_uses_stdin_and_checks_digest(self):
        origin = backend.allowed("dev")
        device = Mock()
        device.current_user.return_value = "0"
        digest = hashlib.sha256(origin.encode()).hexdigest()
        device.shell.side_effect = lambda *args, **kwargs: digest if "sha256sum" in args else ""
        backend.configure(device, "review", origin)
        data = device.invoke.call_args
        self.assertEqual(data.kwargs["stdin"], origin.encode())
        self.assertNotIn(origin, str(data.args))
        self.assertIn("umask 077; set -C;", data.args[6])
        temp = data.args[-1]
        self.assertTrue(temp.startswith(backend.FILE + "."))
        ops = [c.args for c in device.shell.call_args_list]
        self.assertIn(("run-as", "dev.cmux.android.treview", "chmod", "600", temp), ops)
        self.assertEqual(ops[-2][-4:], ("mv", "-f", temp, backend.FILE))
        self.assertEqual(ops[-1][-3:], ("rm", "-f", temp))

    def test_refuses_wrong_user_digest_or_tag_and_cleans_up(self):
        device = Mock()
        with self.assertRaises(Problem):
            backend.configure(device, None, "")
        device.check.assert_not_called()
        device.current_user.return_value = "10"
        with self.assertRaises(Problem):
            backend.configure(device, "review", "")
        device.shell.assert_not_called()
        device.current_user.return_value = "0"
        device.shell.return_value = "different"
        with self.assertRaises(Problem):
            backend.configure(device, "review", backend.allowed("dev"))
        self.assertFalse(any("mv" in c.args for c in device.shell.call_args_list))
        self.assertIn("rm", device.shell.call_args.args)

    def test_clearing_removes_only_the_override(self):
        device = Mock()
        device.current_user.return_value = "0"
        backend.configure(device, "review", "")
        device.invoke.assert_not_called()
        self.assertEqual(device.shell.call_args.args, ("run-as", "dev.cmux.android.treview", "rm", "-f", backend.FILE))


if __name__ == "__main__":
    unittest.main()
