#!/usr/bin/env python3
"""nightly-next-one builds the nearest deltas with no key beside the bundle's checks, and signs them after.

appcast-with-nearest-deltas.sh `prebuild` (one-job.sh deltas-start, in the background) fetches the bases and runs
BinaryDelta with no Sparkle key; the keyed run after the stray check takes those bases and deltas when the
prebuild's `done` names this build and DMG, and fetches and builds as before otherwise. Run 44893172356 spent
269 s in the keyed step, on the critical path to the feed (2026-11-21). The tools are stubs that log their calls.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh"

sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_next_previous_dmgs as previous_dmgs  # noqa: E402

FETCH = """#!/usr/bin/env python3
import os, sys
if "--save" in sys.argv:
    open(os.environ["LOG"], "a").write("save\\n")
    sys.exit(0)
out = sys.argv[sys.argv.index("--out") + 1]
open(os.environ["LOG"], "a").write("fetch\\n")
open(os.environ["LOG"] + ".args", "a").write(" ".join(sys.argv[1:]) + "\\n")
for build in ("300", "200"):
    open(os.path.join(out, f"cmux-nightly-next-macos-arm64-{build}.dmg"), "w").write(build)
"""
SPARKLE = """#!/usr/bin/env bash
set -euo pipefail
echo "sparkle prebuild_only=${SPARKLE_PREBUILD_ONLY_DIR:-} key=${SPARKLE_PRIVATE_KEY:+yes} prebuilt=${SPARKLE_PREBUILT_DELTAS_DIR:-} previous=${SPARKLE_PREVIOUS_ARCHIVES_DIR:-}" >> "$LOG"
if [ -n "${SPARKLE_PREBUILD_ONLY_DIR:-}" ]; then
  for base in "$SPARKLE_PREVIOUS_ARCHIVES_DIR"/*.dmg; do b="${base##*-}"; echo delta > "$SPARKLE_PREBUILD_ONLY_DIR/x-${b%.dmg}.delta"; done
  exit 0
fi
[ -n "${SPARKLE_PRIVATE_KEY:-}" ]
echo '<rss><item>sparkle:deltas</item></rss>' > "$3"
for base in "${SPARKLE_PREVIOUS_ARCHIVES_DIR:-/nonexistent}"/*.dmg; do
  [ -f "$base" ] || continue
  b="${base##*-}"; echo delta > "${SPARKLE_DELTA_NAME_PREFIX}${NIGHTLY_BUILD}-${b%.dmg}.delta"
done
"""


class DeltasBesideChecksTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        ci = self.tmp / "scripts/ci"
        (ci / "nightly-steps").mkdir(parents=True)
        shutil.copy(SCRIPT, ci / "nightly-steps" / SCRIPT.name)
        files = {
            ci / "nightly_next_previous_dmgs.py": FETCH,
            ci / "drop-previous-nightlies-with-other-sparkle-key.sh": "#!/usr/bin/env bash\necho drop >> \"$LOG\"\n",
            # `check` (does the live item list a delta?) answers CHECK_EXIT, no by default; the rest succeed.
            ci / "nightly_next_delta_check.py": "#!/usr/bin/env python3\nimport os, sys\n"
            "sys.exit(int(os.environ.get('CHECK_EXIT', '1')) if sys.argv[1] == 'check' else 0)\n",
            ci / "nightly-sparkle-key.sh": "#!/usr/bin/env bash\necho THE-KEY\n",
            self.tmp / "scripts/sparkle_generate_appcast.sh": SPARKLE,
        }
        for path, text in files.items():
            path.write_text(text)
            path.chmod(0o755)
        (self.tmp / "cmux-nightly-next-macos-arm64-400.dmg").write_text("the new build")
        self.log = self.tmp / "log"
        self.env = {
            "PATH": os.environ["PATH"], "HOME": str(self.tmp), "LOG": str(self.log), "RUNNER_TEMP": str(self.tmp / "temp"),
            "NIGHTLY_DMG_IMMUTABLE": "cmux-nightly-next-macos-arm64-400.dmg", "NIGHTLY_DMG_RELEASE": "cmux-nightly-next-macos-arm64-400.dmg",
            "NIGHTLY_APPCAST": "appcast-arm64.xml", "CHANNEL_RELEASE_TAG": "nightly-next", "CHANNEL_DMG_PREFIX": "cmux-nightly-next-macos",
            "NIGHTLY_VARIANT": "arm64", "NIGHTLY_BUILD": "400", "NIGHTLY_NEXT_FEED_BASE": "https://example.invalid/nightly-next",
            "NIGHTLY_NEXT_SPARKLE_PUBLIC_KEY": "pub", "GITHUB_STEP_SUMMARY": str(self.tmp / "summary"),
        }
        (self.tmp / "temp").mkdir()

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_script(self, *args: str, **extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", "scripts/ci/nightly-steps/appcast-with-nearest-deltas.sh", *args], cwd=self.tmp,
                              env={**self.env, **extra}, capture_output=True, text=True, timeout=60)

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def test_the_keyed_run_signs_what_the_keyless_prebuild_built(self) -> None:
        pre = self.run_script("prebuild")
        self.assertEqual(pre.returncode, 0, pre.stderr)
        self.assertEqual(self.calls()[:2], ["fetch", "drop"])
        self.assertIn("key= ", self.calls()[2], "the prebuild runs BinaryDelta with no key")
        prebuilt = self.tmp / "temp/nightly-next-prebuilt"
        self.assertEqual(sorted(p.name for p in (prebuilt / "deltas").iterdir()), ["x-200.delta", "x-300.delta"])
        self.assertTrue((prebuilt / "done").read_text().startswith("400 "))
        self.log.unlink()
        keyed = self.run_script()
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        calls = self.calls()
        self.assertNotIn("fetch", calls, "the keyed run fetches no base again")
        self.assertEqual(len(calls), 1, calls)
        self.assertIn("key=yes", calls[0])
        self.assertIn(f"prebuilt={prebuilt}/deltas", calls[0])
        self.assertIn(f"previous={prebuilt}/bases", calls[0])
        self.assertIn("Taking the bases and deltas the keyless prebuild made for 400", keyed.stdout)

    def test_the_prebuild_and_the_keyed_fetch_use_the_kept_dmgs(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        cache = f"--cache-dir {self.tmp}/.cmux-nightly-next-dmg-cache "
        self.assertIn(cache, Path(str(self.log) + ".args").read_text())

    def test_the_deltas_after_the_feed_sign_what_the_prebuild_built(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        self.log.unlink()
        after = self.run_script("after-feed")
        self.assertEqual(after.returncode, 0, after.stderr)
        calls = self.calls()
        self.assertEqual(calls[0], "save", "the final DMG is kept for the next build first")
        self.assertNotIn("fetch", calls, "the post-feed run fetches no base the prebuild has")
        prebuilt = self.tmp / "temp/nightly-next-prebuilt"
        self.assertIn(f"prebuilt={prebuilt}/deltas", calls[1])
        self.assertIn("key=yes", calls[1])

    def test_the_deltas_after_the_feed_build_what_a_stopped_prebuild_left(self) -> None:
        after = self.run_script("after-feed")
        self.assertEqual(after.returncode, 0, after.stderr)
        calls = self.calls()
        self.assertEqual(calls[:3], ["save", "fetch", "drop"])
        self.assertIn("prebuilt= ", calls[3])

    def test_the_feed_waits_for_the_notes_only_when_the_deltas_follow_it(self) -> None:
        tooling = self.tmp / "tooling/ci"
        tooling.mkdir(parents=True)
        (tooling / "background_build.py").write_text(
            "#!/usr/bin/env python3\nimport os, sys\n"
            "open(os.environ['LOG'], 'a').write(sys.argv[1] + ' ' + sys.argv[-1] + '\\n')\n"
            "sys.exit(1 if sys.argv[1] == 'join' and os.environ.get('JOIN_FAILS') == sys.argv[-3] else 0)\n")
        state = self.tmp / "temp/nightly-helper-builds"
        state.mkdir(parents=True)
        for name in ("nearest-deltas", "notes-span"):
            (state / f"{name}.pid").write_text("1")
        script = ROOT / "scripts/ci/nightly-steps/one-job.sh"

        def join(**extra: str) -> list[str]:
            self.log.unlink(missing_ok=True)
            done = subprocess.run(["bash", str(script), "deltas-join"], cwd=self.tmp, capture_output=True, text=True,
                                  env={**self.env, "PUBLISH_TOOLING": str(self.tmp / "tooling"), **extra}, timeout=60)
            self.assertEqual(done.returncode, 0, done.stderr)
            return self.calls()

        self.assertEqual(join(), ["join 900", "join 900"], "the split path waits for both")
        # stop's last argument is the name; join's is the timeout, and the notes are the second name.
        # An unfinished prebuild gets a bounded grace (ask-1f1e9b8ec5), so the feed's first item carries its deltas.
        self.assertEqual(join(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true"), ["join 150", "join 900"])
        self.assertEqual(join(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true", NIGHTLY_NEXT_PREBUILD_GRACE_SECONDS="60"),
                         ["join 60", "join 900"])
        # Past the grace it is stopped and the deltas follow the feed.
        self.assertEqual(join(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true", JOIN_FAILS="nearest-deltas"),
                         ["join 150", "stop nearest-deltas", "join 900"])
        (state / "nearest-deltas.status").write_text("0")
        self.assertEqual(join(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true"), ["join 900", "join 900"],
                         "a prebuild that finished in time is joined, and its work signed before the feed")

    def test_detach_overlaps_the_grace_but_finishes_before_the_key(self) -> None:
        helper = self.tmp / "one-job.sh"
        shutil.copy(SCRIPT.with_name(helper.name), helper)
        state = self.tmp / "temp/nightly-helper-builds"
        state.mkdir(parents=True)
        for name in ("nearest-deltas", "notes-span"):
            (state / f"{name}.pid").touch()
        ci = self.tmp / "ci"
        ci.mkdir()
        # A rendezvous, not a timing threshold. The join cannot finish until detach starts.
        (ci / "background_build.py").write_text(
            "import os, sys, pathlib, time\n"
            "name = sys.argv[4]\n"
            "if name == 'nearest-deltas' and os.getenv('OVERLAP'):\n"
            "    for _ in range(500):\n"
            "        if pathlib.Path('detaching').exists(): break\n"
            "        time.sleep(0.01)\n"
            "    else: sys.exit(1)\n"
            "open(os.environ['LOG'], 'a').write(sys.argv[1] + ' ' + name + '\\n')\n"
        )
        (self.tmp / "final-dmg-mount.sh").write_text(
            'test "$1" = detach || exit 2\n'
            'echo detach >> "$LOG"\n'
            'touch detaching\n'
            'exit 9\n'
        )

        def run(**extra: str) -> list[str]:
            self.log.unlink(missing_ok=True)
            (self.tmp / "detaching").unlink(missing_ok=True)
            env = {**self.env, "PUBLISH_TOOLING": str(self.tmp), "CMUX_FINAL_DMG_MOUNT": str(self.tmp / "mnt"),
                   "NIGHTLY_NEXT_DELTAS_AFTER_FEED": "true", **extra}
            done = subprocess.run(["bash", str(helper), "deltas-join"], env=env, cwd=self.tmp,
                                  capture_output=True, text=True, timeout=15)
            self.assertEqual(done.returncode, 9, done.stderr)  # wait propagates the helper's failure
            return self.calls()

        joins = ["join nearest-deltas", "join notes-span"]
        self.assertEqual(run(OVERLAP="1"), ["detach", *joins])
        (state / "size-budget.pid").touch()
        self.assertEqual(run(), [*joins, "stop size-budget", "detach"])
        (state / "size-budget.status").touch()
        self.assertEqual(run(OVERLAP="1"), ["detach", *joins])
        (state / "nearest-deltas.status").touch()
        self.assertEqual(run(), [*joins, "detach"])

    def test_final_dmg_staging_clones_or_copies_the_same_bytes(self) -> None:
        # The real one-job mode runs on both files. Simulate clone support
        # and rejection without depending on the test runner's filesystem.
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        cp = fake_bin / "cp"
        cp.write_text(
            "#!/usr/bin/env bash\n"
            'printf "%s\\n" "$1" >> "$LOG"\n'
            'if [ "$1" = -c ]; then\n'
            '  shift\n'
            '  [ "$CLONE_OK" = true ] || exit 1\n'
            "fi\n"
            'exec /bin/cp "$@"\n'
        )
        cp.chmod(0o755)
        prefix = self.env["CHANNEL_DMG_PREFIX"]
        rolling = self.tmp / f"{prefix}-arm64.dmg"
        rolling.write_bytes(b"rolling")
        immutable = self.tmp / self.env["NIGHTLY_DMG_IMMUTABLE"]
        script = ROOT / "scripts/ci/nightly-steps/one-job.sh"
        for success, expected in (("true", ["-c"]), ("false", ["-c", immutable.name])):
            with self.subTest(clone=success):
                self.log.unlink(missing_ok=True)
                shutil.rmtree(self.tmp / "final-dmg", ignore_errors=True)
                done = subprocess.run(
                    ["bash", str(script), "final-dmg"], cwd=self.tmp,
                    env={**self.env, "CLONE_OK": success, "LC_ALL": "C", "PATH": f"{fake_bin}:{self.env['PATH']}"},
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(self.calls(), expected)
                for src in (rolling, immutable):
                    staged = self.tmp / "final-dmg" / src.name
                    self.assertEqual(staged.read_bytes(), src.read_bytes())
                    self.assertNotEqual(staged.stat().st_ino, src.stat().st_ino)

    def test_the_feed_never_waits_on_the_size_budget(self) -> None:
        # The size budget (a report; red fails a step after the feed) held the keyed appcast step in the deltas join.
        # Stop an unfinished advisory worker before the key without joining it; completed receipts stay inspectable.
        tooling = self.tmp / "tooling/ci"
        tooling.mkdir(parents=True)
        (tooling / "background_build.py").write_text(
            "#!/usr/bin/env python3\nimport os, sys\n"
            "name = sys.argv[sys.argv.index('--state') + 2]\n"
            "open(os.environ['LOG'], 'a').write(sys.argv[1] + ' ' + name + '\\n')\n"
            "sys.exit(1 if sys.argv[1] == 'join' and os.environ.get('JOIN_FAILS') == name else 0)\n")
        state = self.tmp / "temp/nightly-helper-builds"
        state.mkdir(parents=True)
        for name in ("nearest-deltas", "notes-span", "size-budget"):
            (state / f"{name}.pid").write_text("1")
        script = ROOT / "scripts/ci/nightly-steps/one-job.sh"
        env = {**self.env, "PUBLISH_TOOLING": str(self.tmp / "tooling"), "GITHUB_ENV": str(self.tmp / "github_env")}

        def run(cmd: str, **extra: str) -> tuple[int, list[str]]:
            self.log.unlink(missing_ok=True)
            done = subprocess.run(["bash", str(script), cmd], cwd=self.tmp, capture_output=True, text=True,
                                  env={**env, **extra}, timeout=60)
            return done.returncode, self.calls()

        normal = ["join nearest-deltas", "join notes-span"]
        self.assertEqual(run("deltas-join", JOIN_FAILS="size-budget"), (0, normal + ["stop size-budget"]))
        (state / "size-budget.status").write_text("0\n")
        self.assertEqual(run("deltas-join", JOIN_FAILS="size-budget"), (0, normal))
        self.assertEqual((state / "size-budget.status").read_text(), "0\n")
        self.assertFalse((self.tmp / "github_env").exists(), "no budget verdict is read before the feed")
        self.assertEqual(run("size-budget-join"), (0, ["join size-budget"]))
        self.assertEqual(run("size-budget-join", JOIN_FAILS="size-budget"), (1, ["join size-budget", "stop size-budget"]))
        # The step after the feed is the one way to it, from the workflow's own wrapper too.
        wrapper = ROOT / "scripts/ci/nightly-steps/inline-26-bundle-size-budget.sh"
        self.assertIn("size-budget-join", wrapper.read_text())
        # A workflow whose older deltas join already read the verdict still fails the step after the feed.
        (state / "size-budget.pid").unlink()
        self.assertEqual(run("size-budget-join", BUDGET_RESULT="failed"), (1, []))
        self.assertEqual(run("size-budget-join"), (0, []))

    def test_the_size_budget_reads_its_own_clone_beside_the_shared_mount(self) -> None:
        # The delta wait detaches the job's one mount before the keyed appcast step attaches the same DMG; the size
        # budget, still running, must hold neither (the same file attached twice: "Resource busy").
        text = (ROOT / "scripts/ci/nightly-steps/verify-final-dmg-bundle-size-budget.sh").read_text()
        self.assertIn('cp -c "$release" "$clone"', text)
        self.assertIn('-noverify', text)
        self.assertLess(text.index('cp -c "$release" "$clone"'), text.index('final-dmg-mount.sh" app'))

    def test_the_feed_item_carries_a_finished_prebuilds_deltas(self) -> None:
        # The release push fires on the feed's first write, so a pushed Mac gets a delta only when that item has one.
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        self.log.unlink()
        keyed = self.run_script(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true")
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        self.assertNotIn("full-only", keyed.stdout)
        self.assertIn("Taking the bases and deltas the keyless prebuild made for 400", keyed.stdout)
        self.assertIn("sparkle:deltas", (self.tmp / "appcast-arm64.xml").read_text())
        self.assertEqual(sorted(p.name for p in self.tmp.glob("*-400-*.delta")),
                         ["cmux-nightly-next-macos-arm64-400-200.delta", "cmux-nightly-next-macos-arm64-400-300.delta"])

    def test_publication_hashes_the_finished_prebuild_dmg_once(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        real_shasum = shutil.which("shasum")
        self.assertIsNotNone(real_shasum)
        fake_bin = self.tmp / "hash-bin"
        fake_bin.mkdir()
        count = self.tmp / "hash-count"
        wrapper = fake_bin / "shasum"
        wrapper.write_text('#!/usr/bin/env bash\nprintf "hash\\n" >> "$HASH_COUNT"\nexec "$REAL_SHASUM" "$@"\n')
        wrapper.chmod(0o755)
        keyed = self.run_script(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true",
                                PATH=f"{fake_bin}:{self.env['PATH']}",
                                HASH_COUNT=str(count), REAL_SHASUM=real_shasum)
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        self.assertIn("Taking the bases and deltas", keyed.stdout)
        self.assertEqual(count.read_text().splitlines(), ["hash"])

    def test_a_failed_digest_cannot_match_a_malformed_receipt(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        prebuilt = self.tmp / "temp/nightly-next-prebuilt"
        (prebuilt / "done").write_text("400 \n")
        fake_bin = self.tmp / "hash-bin"
        fake_bin.mkdir()
        wrapper = fake_bin / "shasum"
        wrapper.write_text("#!/usr/bin/env bash\nexit 1\n")
        wrapper.chmod(0o755)
        self.log.unlink()
        keyed = self.run_script(PATH=f"{fake_bin}:{self.env['PATH']}")
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        self.assertEqual(self.calls()[:2], ["fetch", "drop"])
        self.assertNotIn("Taking the bases and deltas", keyed.stdout)

    def test_the_feed_item_is_full_only_without_a_finished_prebuild(self) -> None:
        keyed = self.run_script(NIGHTLY_NEXT_DELTAS_AFTER_FEED="true")
        # (The stub appcast writer always writes sparkle:deltas, which full_only then refuses: its exit is not read.)
        self.assertIn("full-only; its deltas follow the feed", keyed.stdout)
        self.assertNotIn("fetch", self.calls(), "no base is fetched before the feed")

    def test_the_deltas_after_the_feed_add_nothing_to_an_item_that_has_them(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        self.log.unlink()
        after = self.run_script("after-feed", CHECK_EXIT="0")
        self.assertEqual(after.returncode, 0, after.stderr)
        self.assertIn("went out with its deltas", after.stdout)
        self.assertEqual(self.calls(), ["save"])
        self.assertFalse((self.tmp / "nightly-deltas").exists())

    def test_the_prebuild_refuses_a_key(self) -> None:
        pre = self.run_script("prebuild", SPARKLE_PRIVATE_KEY="leaked")
        self.assertNotEqual(pre.returncode, 0)
        self.assertEqual(self.calls(), [])

    def test_a_prebuild_of_another_build_or_dmg_is_not_taken(self) -> None:
        self.assertEqual(self.run_script("prebuild").returncode, 0)
        (self.tmp / "cmux-nightly-next-macos-arm64-400.dmg").write_text("a different DMG")
        self.log.unlink()
        keyed = self.run_script()
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        calls = self.calls()
        self.assertEqual(calls[:2], ["fetch", "drop"], "a DMG the prebuild did not diff is fetched and built as before")
        self.assertIn("prebuilt= ", calls[2])

    def test_a_failed_prebuild_leaves_the_keyed_run_as_before(self) -> None:
        fetch = self.tmp / "scripts/ci/nightly_next_previous_dmgs.py"
        fetch.write_text("#!/usr/bin/env python3\nimport sys; sys.exit(3)\n")
        self.assertNotEqual(self.run_script("prebuild").returncode, 0)
        self.assertFalse((self.tmp / "temp/nightly-next-prebuilt/done").exists())
        fetch.write_text(FETCH)
        keyed = self.run_script()
        self.assertEqual(keyed.returncode, 0, keyed.stderr)
        self.assertEqual(self.calls()[:2], ["fetch", "drop"])


class PreviousDmgCacheTest(unittest.TestCase):
    def test_clone_fallback_and_portable_copy_preserve_bytes_and_retention(self):
        for outcome in ("clone", "fallback", "linux"):
            with self.subTest(outcome=outcome), tempfile.TemporaryDirectory() as scratch:
                root = Path(scratch)
                source = root / "cmux-arm64-3.dmg"
                source.write_bytes(b"new data")
                cache = root / "cache"
                cache.mkdir()
                for i in (1, 2, 3):
                    (cache / f"cmux-arm64-{i}.dmg").write_bytes(b"old")

                def copy(args, **kwargs):
                    self.assertEqual(args[:2], ["/bin/cp", "-c"])
                    dest = Path(args[-1])
                    self.assertFalse(dest.exists())
                    self.assertEqual((cache / source.name).read_bytes(), b"old")
                    if outcome == "fallback":
                        dest.write_bytes(b"partial")
                        raise subprocess.CalledProcessError(1, args)
                    shutil.copyfile(source, dest)

                platform = "linux" if outcome == "linux" else "darwin"
                with patch.object(previous_dmgs.sys, "platform", platform), \
                     patch.object(previous_dmgs, "run_bounded", side_effect=copy) as command:
                    self.assertEqual(previous_dmgs.save_to_cache(source, cache, "cmux", "arm64", 2),
                                     ["cmux-arm64-1.dmg"])
                    self.assertEqual(command.call_count, 0 if outcome == "linux" else 1)
                self.assertEqual((cache / source.name).read_bytes(), b"new data")
                self.assertEqual({p.name for p in cache.iterdir()},
                                 {"cmux-arm64-2.dmg", "cmux-arm64-3.dmg"})
                source.write_bytes(b"changed")
                self.assertEqual((cache / source.name).read_bytes(), b"new data")

    def test_failed_copy_leaves_existing_cache_entry_intact(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            source = root / "cmux-arm64-3.dmg"
            source.write_bytes(b"new")
            cache = root / "cache"
            cache.mkdir()
            target = cache / source.name
            target.write_bytes(b"old")
            with patch.object(previous_dmgs.sys, "platform", "darwin"), \
                 patch.object(previous_dmgs, "run_bounded", side_effect=OSError("clone unavailable")), \
                 patch.object(previous_dmgs.shutil, "copyfile", side_effect=OSError("disk")):
                with self.assertRaises(OSError):
                    previous_dmgs.save_to_cache(source, cache, "cmux", "arm64", 2)
            self.assertEqual(target.read_bytes(), b"old")
            self.assertEqual(list(cache.iterdir()), [target])


if __name__ == "__main__":
    unittest.main()
