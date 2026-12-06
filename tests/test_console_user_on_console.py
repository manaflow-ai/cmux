"""The console user is the session on the console, not the last login."""
import importlib.util
import os
import plistlib
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ioreg(entries):
    return plistlib.dumps({'IOConsoleUsers': entries}).decode()


ON_CONSOLE = {'kCGSSessionOnConsoleKey': True, 'kCGSSessionUserNameKey': 'runner'}
HIDDEN = {'kCGSSessionOnConsoleKey': False, 'kCGSSessionUserNameKey': 'cmuxci-gui-01'}


class Fake:
    """ioreg answers with `entries`; /dev/console's owner is the hidden login."""

    def __init__(self, entries, ioreg_fails=False):
        self.entries, self.ioreg_fails = entries, ioreg_fails

    def answer(self, args):
        if args[0] == 'ioreg':
            return (1, '', 'no') if self.ioreg_fails else (0, ioreg(self.entries), '')
        if args[0] == 'stat':
            return 0, 'cmuxci-gui-01\n', ''
        if args[:2] == ['id', '-u']:
            return 0, '501\n', ''
        if args[:2] == ['id', '-un']:
            return 0, 'runner\n', ''
        raise AssertionError(args)


class Preflight(unittest.TestCase):
    def setUp(self):
        self.m = load(os.path.join(ROOT, 'scripts', 'ci', 'preflight-e2e-gui-activation.py'), 'preflight_gui')

    def use(self, fake):
        self.m.run = lambda args, *a, **k: fake.answer(args)

    def test_hidden_last_login_does_not_replace_console_session(self):
        self.use(Fake([HIDDEN, ON_CONSOLE]))
        self.assertEqual(self.m.console_user(), ('runner', '501'))

    def test_no_session_on_console(self):
        self.use(Fake([HIDDEN]))
        self.assertEqual(self.m.console_user(), (None, None))

    def test_ioreg_failure_falls_back_to_dev_console(self):
        self.use(Fake([], ioreg_fails=True))
        self.assertEqual(self.m.console_user(), ('cmuxci-gui-01', '501'))


class HostAgent(unittest.TestCase):
    def setUp(self):
        self.m = load(os.path.join(ROOT, 'scripts', 'release-media', 'host_agent.py'), 'host_agent')

    def use(self, fake):
        class Result:
            def __init__(self, status, out):
                self.returncode, self.stdout = status, out

        def run(args, check=True, **_):
            status, out, _ = fake.answer(args)
            if check and status:
                raise RuntimeError(args)
            return Result(status, out)

        self.m.run = run

    def test_hidden_last_login_passes_the_gate(self):
        self.use(Fake([HIDDEN, ON_CONSOLE]))
        self.assertEqual(self.m.console_session_user(), 'runner')
        self.m.check_console_user()

    def test_other_console_user_still_refuses(self):
        self.use(Fake([{'kCGSSessionOnConsoleKey': True, 'kCGSSessionUserNameKey': 'someone'}]))
        with self.assertRaises(self.m.AgentError):
            self.m.check_console_user()


if __name__ == '__main__':
    unittest.main()
