"""Every actions/create-github-app-token step sets NODE_USE_ENV_PROXY=1.

v3 of the action refuses to start when a proxy variable is set and Node's native proxy support is off ("A proxy
environment variable is set, but Node.js native proxy support is not enabled. Set NODE_USE_ENV_PROXY=1 for this
action step."). The fleet Mac runners set one, so on them every mint died; the steps are continue-on-error, so the
job went on with an empty token. ios verify then posted its proof on the read-only CI pool token and GitHub refused
it ("Resource not accessible by integration (addComment)", runs 46269211449, 46272811854, 46276065897,
46281975347 on 2026-11-29): a pass made, nothing posted. This test names any step that mints without it.
"""
import pathlib
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
ACTION = "actions/create-github-app-token@"


def steps(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "steps" and isinstance(value, list):
                yield from (s for s in value if isinstance(s, dict))
            else:
                yield from steps(value)
    elif isinstance(node, list):
        for item in node:
            yield from steps(item)


class AppTokenProxyEnv(unittest.TestCase):
    def test_every_mint_enables_native_proxy(self):
        files = sorted((ROOT / ".github").rglob("*.yml")) + sorted((ROOT / ".github").rglob("*.yaml"))
        missing, seen = [], 0
        for path in files:
            text = path.read_text()
            if ACTION not in text:
                continue
            for step in steps(yaml.safe_load(text)):
                if str(step.get("uses", "")).startswith(ACTION):
                    seen += 1
                    if str((step.get("env") or {}).get("NODE_USE_ENV_PROXY")) != "1":
                        missing.append(f"{path.relative_to(ROOT)}: {step.get('name') or step.get('id') or '?'}")
        self.assertGreater(seen, 0)
        self.assertEqual(missing, [], "set env NODE_USE_ENV_PROXY: \"1\" on these app-token steps")


if __name__ == "__main__":
    unittest.main()
