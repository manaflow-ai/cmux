#!/usr/bin/env python3
"""No xtrace of a signing or notary script prints a secret.

A `bash -x` debug run of notarize-nightly-dmg.sh printed the App Store Connect key (base64) into a world-readable
log on a fleet Mac (2026-12-10): notary_auth_init's `printf '%s' "$ASC_API_KEY_P8_BASE64"` is traced with the value
expanded. Rules, for every scripts/ci shell script (outside tests) that names a signing or notary secret:
  1. it runs the guard `{ set +x; } 2>/dev/null` before any line that expands a secret;
  2. nothing after the guard turns xtrace back on;
  3. run under `bash -x` (and with SHELLOPTS=xtrace inherited), a fake secret read right after the guard never
     reaches the trace;
  4. scripts/ci/lib/notary-auth.sh (sourced, so it cannot switch the caller's trace off for good) decodes a fake key
     under `set -x` without tracing it, and gives the caller its xtrace back.
Fix a red: python3 tests/test_secret_scripts_never_trace.py --fix inserts the guard (rule 1).
"""
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = "{ set +x; } 2>/dev/null  # signing/notary secrets: never in an xtrace (tests/test_secret_scripts_never_trace.py)"
NAMES = (
    "ASC_API_KEY_P8_BASE64", "APPLE_CERTIFICATE_BASE64", "APPLE_CERTIFICATE_PASSWORD", "SPARKLE_PRIVATE_KEY",
    "SPARKLE_NEXT_PRIVATE_KEY",
)
NAMED = re.compile("|".join(NAMES))
EXPANDS = re.compile(r"\$\{?(?:" + "|".join(NAMES) + r")\b")
RETRACE = re.compile(r"^\s*set\s+(-[a-zA-Z]*x|-o\s+xtrace)\b")
# Sourced libraries: they must not switch the caller's xtrace off for good (rule 4 covers notary-auth.sh).
SOURCED = {
    "scripts/ci/lib/notary-auth.sh": "decodes the notary key (rule 4)",
    "scripts/ci/lib/signing-runtime-guard.sh": "names the secrets only to unset them",
}


def secret_scripts():
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "*.sh"], capture_output=True, text=True, check=True)
    for rel in out.stdout.split():
        # scripts/ci is this folder's; cmux's other scripts carry the same guard (manaflow-ai/cmux#79581).
        if not rel.startswith("scripts/ci/") or "/tests/" in rel or rel in SOURCED:
            continue
        try:
            text = (ROOT / rel).read_text()
        except (OSError, UnicodeDecodeError):
            continue
        if NAMED.search(text):
            yield rel, text


def insert_guard(text):
    lines = text.split("\n")
    if GUARD in lines:
        return text
    for i, line in enumerate(lines):
        if re.match(r"^set -[a-z]*e", line):
            lines.insert(i + 1, GUARD)
            return "\n".join(lines)
    i = 1 if lines and lines[0].startswith("#!") else 0
    while i < len(lines) and lines[i].startswith("#"):
        i += 1
    lines.insert(i, GUARD)
    return "\n".join(lines)


def fake_env(extra=None):
    env = {k: v for k, v in os.environ.items() if k not in NAMES and k != "SHELLOPTS"}
    env.update({n: f"FAKE-SECRET-{n}-a1b2c3" for n in NAMES})
    env.update(extra or {})
    return env


class SecretScriptsNeverTrace(unittest.TestCase):
    def test_every_secret_script_guards_before_its_first_secret(self):
        missing, early, retrace = [], [], []
        for rel, text in secret_scripts():
            lines = text.split("\n")
            if GUARD not in lines:
                missing.append(rel)
                continue
            g = lines.index(GUARD)
            early += [f"{rel}:{i + 1}" for i, line in enumerate(lines[:g]) if EXPANDS.search(line)]
            retrace += [f"{rel}:{g + 2 + i}" for i, line in enumerate(lines[g + 1:]) if RETRACE.match(line)]
        self.assertEqual(missing, [], "scripts naming a secret without the no-trace guard; run --fix")
        self.assertEqual(early, [], "a secret expanded before the no-trace guard")
        self.assertEqual(retrace, [], "xtrace turned back on after the no-trace guard")

    def test_a_trace_after_the_guard_never_prints_a_secret(self):
        reads = "".join(f'printf "%s" "${n}" >/dev/null\n' for n in NAMES) + "echo GUARD_REACHED\n"
        for rel, text in secret_scripts():
            lines = text.split("\n")
            if GUARD not in lines:
                continue
            prefix = "\n".join(l for l in lines[: lines.index(GUARD) + 1] if not l.startswith("#!"))
            for extra in ({}, {"SHELLOPTS": "xtrace"}):
                with self.subTest(script=rel, env=extra):
                    r = subprocess.run(["bash", "-x", "-c", prefix + "\n" + reads], capture_output=True, text=True,
                                       env=fake_env(extra), timeout=30)
                    self.assertIn("GUARD_REACHED", r.stdout, r.stderr[-500:])
                    self.assertNotIn("FAKE-SECRET", r.stderr + r.stdout)

    def test_notary_auth_decodes_the_key_untraced_and_restores_the_trace(self):
        key = "FAKE-SECRET-P8-KEY-CONTENT-d4e5f6"
        b64 = subprocess.run(["base64"], input=key, capture_output=True, text=True, check=True).stdout.strip()
        with tempfile.TemporaryDirectory() as d:
            script = (
                f'source "{ROOT}/scripts/ci/lib/notary-auth.sh"\n'
                "set -x\n"
                f'notary_auth_init "{d}"\n'
                'case $- in *x*) echo XTRACE_STILL_ON ;; esac\n'
                f'cat "{d}"/notary-key/*.p8 >/dev/null\n'
            )
            env = fake_env({"ASC_API_KEY_ID": "KEYID12345", "ASC_API_ISSUER_ID": "issuer-0000",
                            "ASC_API_KEY_P8_BASE64": b64})
            r = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env=env, timeout=30)
            self.assertEqual(r.returncode, 0, r.stderr[-500:])
            self.assertIn("XTRACE_STILL_ON", r.stdout)
            self.assertNotIn(b64, r.stderr)
            self.assertNotIn(key, r.stderr)

    def test_the_guard_insert_is_idempotent_and_goes_after_set_e(self):
        src = "#!/bin/bash\n# head\nset -euo pipefail\nx=\"$APPLE_CERTIFICATE_PASSWORD\"\n"
        once = insert_guard(src)
        self.assertEqual(once.split("\n")[3], GUARD)
        self.assertEqual(insert_guard(once), once)


if __name__ == "__main__":
    if "--fix" in sys.argv:
        for rel, text in secret_scripts():
            new = insert_guard(text)
            if new != text:
                (ROOT / rel).write_text(new)
                print("fixed", rel)
        sys.exit(0)
    unittest.main()
