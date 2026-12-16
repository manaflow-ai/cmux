#!/usr/bin/env python3
"""side-instance.sh launch gives a fleet step's own HOME a login keychain when it has none.

A fleet step runs with its own empty HOME, which has no keychain: the copy's first login-Keychain write (the Cloud
install key) asked SecurityAgent to create one, nobody answered, and the copy never minted its install token
(cloud-mvp readback run 46230376495: "keychain(-25308: User interaction is not allowed.)"). Only in a step
(CMUX_CI_STEP_KEY) whose HOME is not the account's, and only when it has no default keychain.
`security` is a stand-in that logs its calls and keeps the default keychain in a file.
"""

import json
import os
import sys
import textwrap
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_side_instance_parked_launch as parked  # noqa: E402

SECURITY = textwrap.dedent('''\
    #!/usr/bin/env python3
    import json, os, sys
    args = sys.argv[1:]
    with open(os.environ["FAKE_SECURITY_LOG"], "a") as log:
        log.write(json.dumps(args) + "\\n")
    state = os.environ["FAKE_SECURITY_DEFAULT"]
    if args[0] == "default-keychain":
        if "-s" in args:
            open(state, "w").write(args[-1])
        elif os.path.exists(state):
            print(f'    "{open(state).read()}"')
        else:
            print("security: SecKeychainCopyDefault: A default keychain could not be found.", file=sys.stderr)
            sys.exit(50)
    elif args[0] == "create-keychain":
        open(args[-1], "w").write("kc")
''')


class SideInstanceStepKeychainTests(parked.SideInstanceParkedLaunchTests):
    def setUp(self):
        super().setUp()
        self.home.mkdir(parents=True, exist_ok=True)  # a step's HOME exists
        security = self.tmp / "bin/fake-security"
        security.write_text(SECURITY)
        security.chmod(0o755)
        self.log = self.tmp / "security.log"
        self.default = self.tmp / "default-keychain"
        self.env.update({"SIDE_INSTANCE_SECURITY": str(security), "FAKE_SECURITY_LOG": str(self.log),
                         "FAKE_SECURITY_DEFAULT": str(self.default)})
        self.env.pop("CMUX_CI_STEP_KEY", None)
        self.env.pop("SIDE_INSTANCE_STEP_KEYCHAIN", None)

    def calls(self) -> list[list[str]]:
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_a_step_home_without_a_keychain_gets_one(self):
        result = self.side("launch", "probe", "--shown", CMUX_CI_STEP_KEY="step-1")
        self.assertEqual(result.returncode, 0, result.stderr)
        kc = Path(self.env["HOME"]).resolve() / "Library/Keychains/cmux-step.keychain-db"
        self.assertIn(f"the step's own login keychain (its HOME had none): ", result.stdout)
        verbs = [c[0] for c in self.calls()]
        self.assertEqual(verbs, ["default-keychain", "create-keychain", "unlock-keychain", "set-keychain-settings",
                                 "list-keychains", "default-keychain"])
        self.assertEqual(Path(self.default.read_text()).resolve(), kc)
        self.assertTrue((Path(self.env["HOME"]) / "Library/Preferences").is_dir())
        # The password is random and never printed.
        password = self.calls()[1][2]
        self.assertGreaterEqual(len(password), 24)
        self.assertNotIn(password, result.stdout + result.stderr)
        self.assertEqual(self.calls()[2][2], password)

    def test_a_home_with_a_default_keychain_is_left_alone(self):
        existing = self.tmp / "existing.keychain-db"
        existing.write_text("kc")
        self.default.write_text(str(existing))
        result = self.side("launch", "probe", "--shown", CMUX_CI_STEP_KEY="step-1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c[0] for c in self.calls()], ["default-keychain"])
        self.assertEqual(self.default.read_text(), str(existing))

    def test_outside_a_step_or_turned_off_nothing_is_asked(self):
        for env in ({}, {"CMUX_CI_STEP_KEY": "step-1", "SIDE_INSTANCE_STEP_KEYCHAIN": "0"}):
            with self.subTest(env=env):
                result = self.side("launch", "probe", "--shown", **env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(self.calls(), [])
                self.assertEqual(self.side("stop", "probe").returncode, 0)

    def test_the_account_home_is_never_touched(self):
        import pwd
        result = self.side("launch", "probe", "--shown", CMUX_CI_STEP_KEY="step-1",
                           HOME=pwd.getpwuid(os.getuid()).pw_dir)
        self.assertEqual(self.calls(), [], result.stderr)


# The parked-launch tests run in their own module; this class only adds the keychain ones.
for _name in [n for n in vars(parked.SideInstanceParkedLaunchTests) if n.startswith("test_")]:
    setattr(SideInstanceStepKeychainTests, _name, None)

if __name__ == "__main__":
    unittest.main()
