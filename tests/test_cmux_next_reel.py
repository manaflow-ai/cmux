#!/usr/bin/env python3
"""scripts/cmux-next/media/reel.py, run as the CLI: pull requests come from the notes once
each, clips are picked from the pr-media listing, a build joins title cards and clips into
one reel with a page listing every pull request, `--publish` uploads them to the build's
pr-media folder, and bad notes are refused."""

from __future__ import annotations

import base64
import html
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import importlib.util

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/media/reel.py"
GIT_FIXTURE_SPEC = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(GIT_FIXTURE_SPEC)
GIT_FIXTURE_SPEC.loader.exec_module(git_fixture_env)
# fc-match: drawtext needs fontconfig's default font, or the cards come out blank.
HAS_FFMPEG = bool(shutil.which("ffmpeg") and shutil.which("ffprobe") and shutil.which("fc-match"))
HAS_OPENSSL = bool(shutil.which("openssl"))
RELEASE_NOTES = ROOT / "scripts/cmux-next/release-notes.py"
RAW = "https://raw.githubusercontent.com/manaflow-ai/cmux/pr-media/"
ODD_TITLE = "it's 100%{pts} : a, b; [c] \\ d\nsecond line"
NOTES = {
    "version": 1, "build": "100", "items": [
        {"title": "Tabs keep their order", "author": "Ada", "pr": 11},
        {"title": "Unrelated commit", "author": "Bob"},
        {"title": "Tabs keep their order, part two", "author": "Ada", "pr": 11},
        {"title": "Sidebar: quieter", "author": "Cy", "pr": 22},
        {"title": "Cold start", "author": "Di", "pr": 44},
        {"title": "No media here", "author": "Ed", "pr": 33},
    ],
}
TREE = {"truncated": False, "tree": [{"path": p, "type": "blob"} for p in (
    # 11: two captures; the head fixture names the one that sorts first.
    "11/aaaaaaaa/next-core-after/tour.mp4",
    "11/bbbbbbbb/next-core-after/tour.mp4",
    "11/aaaaaaaa/next-core-before/tour.mp4",
    # 22: two captures and no head, so the pick is by name and says so.
    "22/cccccccc/next-core-after/tour.mp4",
    "22/dddddddd/next-new-tab-after/tour.mp4",
    # 44: only a before clip and a hand-posted clip.
    "44/eeeeeeee/next-core-before/tour.mp4",
    "44/44-cold-before-after.mp4",
    # 33 has nothing; 99 is not in the notes.
    "99/ffffffff/next-core-after/tour.mp4",
)]}


def reel(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True, timeout=240)


def write(path: Path, data) -> Path:
    path.write_text(data if isinstance(data, str) else json.dumps(data), encoding="utf-8")
    return path


def duration(path: Path) -> float:
    return float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                                 str(path)], capture_output=True, text=True, check=True).stdout)


class DryRunTests(unittest.TestCase):
    def test_plan_from_notes_and_listing(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            done = reel("--build", "100", "--notes", str(write(tmp / "notes.json", NOTES)),
                        "--tree", str(write(tmp / "tree.json", TREE)),
                        "--heads", str(write(tmp / "heads.json", {"11": "aaaaaaaa" + "0" * 32})),
                        "--out", str(tmp / "out"), "--dry-run", "--allow-unsigned")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(sorted(p.name for p in (tmp / "out").iterdir()), ["reel.json"])
            report = json.loads((tmp / "out/reel.json").read_text())
        prs = {p["pr"]: p for p in report["prs"]}
        self.assertEqual([p["pr"] for p in report["prs"]], [11, 22, 44, 33])
        self.assertEqual(prs[11]["title"], "Tabs keep their order")
        self.assertEqual(prs[11]["clip"], RAW + "11/aaaaaaaa/next-core-after/tour.mp4")
        self.assertNotIn("note", prs[11])
        self.assertEqual(prs[22]["clip"], RAW + "22/dddddddd/next-new-tab-after/tour.mp4")
        self.assertIn("head unknown", prs[22]["note"])
        self.assertEqual((prs[44]["source"], prs[44]["clip"]), ("manual", RAW + "44/44-cold-before-after.mp4"))
        self.assertEqual(prs[33]["clip"], "no clip")
        self.assertIsNone(report["reel"])

    def test_notes_without_items_use_the_pr_suffix_of_each_change(self):
        notes = {"build": "100", "changes": ["fix: a (#5)", "chore: b", "fix: c again (#5)", "feat: d (#6)"]}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            done = reel("--build", "100", "--notes", str(write(tmp / "notes.json", notes)),
                        "--tree", str(write(tmp / "tree.json", {"tree": []})), "--out", str(tmp / "out"), "--dry-run",
                        "--allow-unsigned")
            self.assertEqual(done.returncode, 0, done.stderr)
            report = json.loads((tmp / "out/reel.json").read_text())
        self.assertEqual([(p["pr"], p["title"], p["clip"]) for p in report["prs"]],
                         [(5, "fix: a", "no clip"), (6, "feat: d", "no clip")])


class FfmpegEnvTests(unittest.TestCase):
    def test_ffmpeg_runs_without_the_publish_steps_secrets(self):
        spec = importlib.util.spec_from_file_location("media_reel", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        seen = {}

        def run(argv, **kwargs):
            seen.update(kwargs["env"])
            return subprocess.CompletedProcess(argv, 0, "", "")

        secrets = {"PR_MEDIA_PRIVATE_TERMS": "secret-host", "GH_TOKEN": "t", "PATH": "/usr/bin"}
        with mock.patch.dict(os.environ, secrets), mock.patch.object(module.subprocess, "run", side_effect=run):
            module.ffmpeg(["-version"], Path("."))
        self.assertEqual(seen.get("PATH"), "/usr/bin")
        self.assertFalse({"PR_MEDIA_PRIVATE_TERMS", "GH_TOKEN"} & set(seen))


class ClipCountTests(unittest.TestCase):
    def setUp(self):
        spec = importlib.util.spec_from_file_location("media_reel_count", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        if not hasattr(self.module, "count_clips"):
            self.skipTest("the Nightly workflow's clip-count companion change has not landed")

    def count(self, **folders):
        repository = {"ref": {"name": "pr-media"}, **folders}
        with mock.patch.object(self.module, "gh", return_value=json.dumps({
            "data": {"repository": repository},
        })) as gh:
            count = self.module.count_clips("manaflow-ai/cmux", [11, 22])
        gh.assert_called_once()
        self.assertIn("pr-media:11", gh.call_args.args[0][3])
        self.assertIn("pr-media:22", gh.call_args.args[0][3])
        self.assertEqual(gh.call_args.kwargs["timeout"], 15)
        return count

    def test_missing_folders_and_non_video_files_produce_zero(self):
        self.assertEqual(self.count(p11=None, p22={"__typename": "Tree", "entries": [
            {"name": "readme.md", "type": "blob"},
        ]}), 0)

    def test_counts_manual_and_nested_tour_clips(self):
        manual = {"__typename": "Tree", "entries": [{"name": "clip.mp4", "type": "blob"}]}
        tour = {"__typename": "Tree", "entries": [
            {"name": "aaaaaaaa", "type": "tree", "object": {"entries": [
                {"name": "next-core-after", "type": "tree", "object": {"entries": [
                    {"name": "tour.mp4", "type": "blob"},
                ]}},
            ]}},
        ]}
        self.assertEqual(self.count(p11=manual, p22=tour), 2)

    def test_an_incomplete_response_does_not_report_zero(self):
        with self.assertRaises(KeyError):
            self.count(p11=None)
        with self.assertRaisesRegex(RuntimeError, "complete clip listing"):
            self.count(ref=None, p11=None, p22=None)


class PrivateTitleTests(unittest.TestCase):
    """A title naming a fleet host or a listed private term is withheld before it reaches the
    log, reel.json or the page, so it cannot refuse the whole reel (nightly run 46309573249)."""

    def test_a_private_name_in_a_title_or_author_is_withheld_from_the_report(self):
        notes = {"build": "100", "items": [
            {"title": "Tabs keep their order", "author": "Ada", "pr": 11},
            {"title": "fix the cmux72 runner's cache", "author": "Bob", "pr": 22},
            {"title": "Sidebar: quieter", "author": "glow-box", "pr": 33},
        ]}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            env = dict(os.environ, GITHUB_ACTIONS="true", PR_MEDIA_PRIVATE_TERMS='["glow-box"]')
            done = subprocess.run([sys.executable, str(SCRIPT), "--build", "100",
                                   "--notes", str(write(tmp / "notes.json", notes)), "--allow-unsigned",
                                   "--tree", str(write(tmp / "tree.json", {"tree": []})),
                                   "--out", str(tmp / "out"), "--dry-run"],
                                  capture_output=True, text=True, timeout=240, env=env)
            self.assertEqual(done.returncode, 0, done.stderr)
            text = (tmp / "out/reel.json").read_text(encoding="utf-8")
        for private in ("cmux72", "glow-box"):
            self.assertNotIn(private, text)
            self.assertNotIn(private, done.stdout + done.stderr)
        prs = {p["pr"]: p for p in json.loads(text)["prs"]}
        self.assertEqual(prs[11]["title"], "Tabs keep their order")
        self.assertEqual(prs[22]["title"], "(withheld: shows a fleet host name)")
        self.assertEqual(prs[22]["author"], "Bob")
        self.assertEqual(prs[33]["author"], "(withheld: shows a personal machine or account name)")
        self.assertIn("#22, #33", done.stderr)

    def test_screened_entries_pass_the_gate(self):
        spec = importlib.util.spec_from_file_location("media_reel_screen", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        env = {"GITHUB_ACTIONS": "true", "PR_MEDIA_PRIVATE_TERMS": '["glow-box"]'}
        entries = [{"pr": 5, "title": "ssh cmux@build-host for logs", "author": "A", "clip": "no clip"},
                   {"pr": 6, "title": "ok", "author": "B", "clip": "x", "error": "open /Users/cmux/x.mp4 failed"}]
        self.assertEqual(module.screen_entries(entries, env), [5, 6])
        with tempfile.TemporaryDirectory() as tmp:
            page = Path(tmp) / "index.html"
            page.write_text(module.render_html("100", "manaflow-ai/cmux", entries, False), encoding="utf-8")
            report = module.pr_media.privacy_module().check_upload(
                [("nightly-next/100/index.html", page)], env=env, ocr=None, out=io.StringIO())
        self.assertFalse(report["refused"])


@unittest.skipUnless(HAS_FFMPEG, "needs ffmpeg")
class BuildTests(unittest.TestCase):
    def test_a_build_over_the_clip_cap_keeps_the_reel_short_and_lists_the_rest(self):
        # Run 46309573249: 68 clips made a reel the publish gate could not read within its OCR limit.
        spec = importlib.util.spec_from_file_location("media_reel_cap", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        cap = module.MAX_REEL_CLIPS
        entries = [{"pr": n, "title": f"Change {n}", "author": "Ada", "clip": f"{RAW}{n}/a/next-core-after/tour.mp4"}
                   for n in range(1, cap + 6)]
        entries.insert(1, {"pr": 900, "title": "No media", "author": "Bo", "clip": module.NO_CLIP})
        made, joined = [], []

        def segment(pr, clip, work):
            made.append(pr)
            return work / f"clip-{pr}.mp4"

        with tempfile.TemporaryDirectory() as out, \
                mock.patch.object(module, "local_clip", side_effect=lambda pr, where, work, repo: work / "in.mp4"), \
                mock.patch.object(module, "make_segment", side_effect=segment), \
                mock.patch.object(module, "make_card", side_effect=lambda pr, title, work: work / f"card-{pr}.mp4"), \
                mock.patch.object(module, "concat", side_effect=lambda segments, out, work: joined.extend(segments)), \
                mock.patch("sys.stderr", new=io.StringIO()) as err:
            self.assertTrue(module.build_reel(entries, Path(out), "manaflow-ai/cmux"))
        self.assertEqual(made, list(range(1, cap + 1)))
        self.assertEqual(len(joined), 2 * cap)
        self.assertEqual([e["pr"] for e in entries if e.get("omitted")], list(range(cap + 1, cap + 6)))
        self.assertIn("5 more clips are not in the reel", err.getvalue())
        page = module.render_html("100", "manaflow-ai/cmux", entries, True)
        self.assertIn("5 more clips are not in the reel; each is linked below.", page)
        self.assertEqual(page.count("not in the reel: it shows the first"), 5)
        self.assertIn(f"{RAW}{cap + 5}/a/next-core-after/tour.mp4", page)

    def test_two_clips_an_odd_title_and_a_pr_without_a_clip(self):
        notes = {"build": "100", "items": [{"title": ODD_TITLE, "author": "Ada", "pr": 11},
                                           {"title": "Sidebar <b>quieter</b>", "author": "Cy", "pr": 22},
                                           {"title": "No media here", "author": "Ed", "pr": 33},
                                           {"title": "Off-branch clip", "author": "Fa", "pr": 44},
                                           {"title": "Local URL clip", "author": "Gi", "pr": 55}]}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            for name in ("a", "b"):
                subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                                "testsrc=size=320x200:rate=10:duration=1", "-pix_fmt", "yuv420p",
                                str(tmp / f"{name}.mp4")], check=True)
            clips = write(tmp / "clips.json", {"11": str(tmp / "a.mp4"), "22": str(tmp / "b.mp4"),
                                                  "44": "https://example.com/x.mp4",
                                                  "55": f"file://{tmp / 'a.mp4'}"})
            out = tmp / "out"
            done = reel("--build", "100", "--notes", str(write(tmp / "notes.json", notes)),
                        "--clips", str(clips), "--out", str(out), "--allow-unsigned")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertNotIn("blank card", done.stderr)
            # Two 1.5 s cards and two 1 s clips.
            self.assertAlmostEqual(duration(out / "reel.mp4"), 5.0, delta=0.5)
            page = (out / "index.html").read_text()
            report = json.loads((out / "reel.json").read_text())
        for title in (ODD_TITLE, "Sidebar <b>quieter</b>", "No media here"):
            self.assertIn(html.escape(title), page)
        self.assertNotIn("<b>quieter", page)
        self.assertIn(">#33</a></td><td>No media here</td><td>Ed</td><td>no clip</td>", page)
        self.assertEqual(report["reel"], "reel.mp4")
        self.assertEqual([(p["pr"], p["clip"] == "no clip") for p in report["prs"]],
                         [(11, False), (22, False), (33, True), (44, False), (55, False)])
        # Clips are fetched only from the pr-media branch; a non-https clip is never a link.
        refused = {p["pr"]: p.get("error", "") for p in report["prs"]}
        self.assertIn("refused URL", refused[44])
        self.assertIn("refused URL", refused[55])
        self.assertNotIn('href="file:', page)

    def test_a_narrow_clip_fills_the_frame_at_2x(self):
        # Leo, 2026-11-16: "the video being so narrow resolution at some points". A tall red clip used to
        # sit in the middle of white bars at 1280x800; now it is on its own blurred copy at 2560x1600.
        notes = {"build": "100", "items": [{"title": "Narrow", "author": "Ada", "pr": 11}]}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                            "color=c=red:size=200x600:rate=10:duration=1", "-pix_fmt", "yuv420p",
                            str(tmp / "narrow.mp4")], check=True)
            out = tmp / "out"
            done = reel("--build", "100", "--notes", str(write(tmp / "notes.json", notes)),
                        "--clips", str(write(tmp / "clips.json", {"11": str(tmp / "narrow.mp4")})),
                        "--out", str(out), "--allow-unsigned")
            self.assertEqual(done.returncode, 0, done.stderr)
            size = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                                   "stream=width,height", "-of", "csv=p=0", str(out / "reel.mp4")],
                                  capture_output=True, text=True, check=True).stdout.strip()
            self.assertEqual(size, "2560,1600")
            # One pixel at the left edge, half a second into the clip (after the 1.5 s card).
            pixel = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-ss", "2", "-i", str(out / "reel.mp4"),
                                    "-frames:v", "1", "-vf", "format=rgb24,crop=2:2:4:800", "-f", "rawvideo",
                                    "-"], capture_output=True, check=True).stdout
        red, green, blue = pixel[:3]
        self.assertGreater(red, 100, pixel)
        self.assertLess(max(green, blue), 80, pixel)


class PublishTests(unittest.TestCase):
    @unittest.skipUnless(HAS_FFMPEG, "needs ffmpeg, ffprobe and fontconfig")
    def test_publish_uploads_the_reel_page_and_report_to_the_build_folder(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                            "testsrc=size=320x200:rate=10:duration=1", "-pix_fmt", "yuv420p",
                            str(tmp / "a.mp4")], check=True)
            gh = tmp / "bin/gh"
            gh.parent.mkdir()
            gh.write_text("#!/bin/sh\necho 'gh: Not Found (HTTP 404)' >&2\nexit 1\n", encoding="utf-8")
            gh.chmod(0o755)
            notes = {"build": "100", "items": [{"title": "Tabs keep their order", "author": "Ada", "pr": 11}]}
            out = tmp / "out"
            # As inside .github/actions/pr-media-publish: a made-up terms list instead
            # of this machine's names, and an OCR tool that reads every frame as clean.
            ocr = tmp / "bin/ocr"
            ocr.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
            ocr.chmod(0o755)
            remote = tmp / "media.git"
            env = git_fixture_env.fixture_env(dict(
                os.environ, PATH=f"{gh.parent}{os.pathsep}{os.environ.get('PATH', '')}",
                GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                GITHUB_ACTIONS="true", PR_MEDIA_PUBLISH_GATE="1", PR_MEDIA_PRIVACY_OCR=str(ocr),
                PR_MEDIA_PRIVATE_TERMS='["glow-box"]', PR_MEDIA_REMOTE_URL=remote.as_uri(),
                PR_MEDIA_CACHE_DIR=str(tmp / "media-cache"),
            ))

            def git(repo, *args):
                return subprocess.run(["git", "-C", str(repo), *args], check=True,
                                      capture_output=True, env=env, timeout=30).stdout

            git_fixture_env.init_repo(remote, "--bare", env=env)
            git(remote, "config", "uploadpack.allowFilter", "true")
            git(remote, "config", "uploadpack.allowAnySHA1InWant", "true")
            seed = git_fixture_env.init_repo(tmp / "seed", "-b", "pr-media", env=env)
            git(seed, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                "commit", "-m", "Initialize media", "--allow-empty")
            git(seed, "push", remote.as_uri(), "pr-media")
            done = subprocess.run([sys.executable, str(SCRIPT), "--build", "100",
                                   "--notes", str(write(tmp / "notes.json", notes)), "--allow-unsigned",
                                   "--clips", str(write(tmp / "clips.json", {"11": str(tmp / "a.mp4")})),
                                   "--out", str(out), "--publish"],
                                  capture_output=True, text=True, timeout=240, env=env)
            self.assertEqual(done.returncode, 0, done.stderr)
            folder = "nightly-next/100"
            for name in ("index.html", "reel.json", "reel.mp4"):
                self.assertEqual(git(remote, "show", f"pr-media:{folder}/{name}"), (out / name).read_bytes())
                self.assertIn(f"{RAW}{folder}/{name}", done.stdout)
            # The page goes up last, so it never links a reel that failed to upload.
            paths = git(remote, "log", "--reverse", "--format=", "--name-only", "pr-media", "--", folder)
            self.assertEqual(paths.decode().split(), [f"{folder}/{name}" for name in ("reel.mp4", "reel.json", "index.html")])

    def test_publish_is_refused_with_a_dry_run(self):
        done = reel("--build", "100", "--out", "/nonexistent", "--dry-run", "--publish")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("--publish", done.stderr)


def keypair(directory: Path) -> tuple[Path, str]:
    """A throwaway Ed25519 key: the PEM file and the raw public key in base64."""
    key = directory / "key.pem"
    subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", str(key)], check=True, capture_output=True)
    der = subprocess.run(["openssl", "pkey", "-in", str(key), "-pubout", "-outform", "DER"],
                         check=True, capture_output=True).stdout
    return key, base64.b64encode(der[-32:]).decode()


class SignatureTests(unittest.TestCase):
    @unittest.skipUnless(HAS_OPENSSL, "needs openssl")
    def test_notes_signed_with_the_given_key_are_accepted(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            key, public = keypair(tmp)
            notes = write(tmp / "100.json", NOTES)
            subprocess.run([sys.executable, str(RELEASE_NOTES), "sign", "--key", str(key), str(notes)],
                           check=True, capture_output=True, stdin=subprocess.DEVNULL)
            done = reel("--build", "100", "--notes", str(notes), "--public-key", public,
                        "--tree", str(write(tmp / "t.json", TREE)), "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertNotIn("unverified", done.stderr)
            self.assertEqual(len(json.loads((tmp / "out/reel.json").read_text())["prs"]), 4)

    @unittest.skipUnless(HAS_OPENSSL, "needs openssl")
    def test_notes_signed_with_another_key_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            key, _ = keypair(tmp)
            notes = write(tmp / "100.json", NOTES)
            subprocess.run([sys.executable, str(RELEASE_NOTES), "sign", "--key", str(key), str(notes)],
                           check=True, capture_output=True, stdin=subprocess.DEVNULL)
            done = reel("--build", "100", "--notes", str(notes), "--tree", str(write(tmp / "t.json", TREE)),
                        "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("bad signature", done.stderr)

    def test_unsigned_notes_are_refused_without_the_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            done = reel("--build", "100", "--notes", str(write(tmp / "100.json", NOTES)),
                        "--tree", str(write(tmp / "t.json", TREE)), "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("--allow-unsigned", done.stderr)
            self.assertFalse((tmp / "out/reel.json").exists())


class RefusalTests(unittest.TestCase):
    def test_a_bad_signature_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            notes = write(tmp / "100.json", NOTES)
            write(tmp / "100.json.sig", "AAAA\n")
            done = reel("--build", "100", "--notes", str(notes), "--tree", str(write(tmp / "t.json", TREE)),
                        "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("bad signature", done.stderr)
            self.assertFalse((tmp / "out/reel.json").exists())

    def test_notes_for_another_build_are_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            done = reel("--build", "101", "--notes", str(write(tmp / "n.json", NOTES)), "--allow-unsigned",
                        "--tree", str(write(tmp / "t.json", TREE)), "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("is build 100, not 101", done.stderr)

    def test_notes_without_a_build_are_refused(self):
        notes = {k: v for k, v in NOTES.items() if k != "build"}
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            done = reel("--build", "100", "--notes", str(write(tmp / "n.json", notes)), "--allow-unsigned",
                        "--tree", str(write(tmp / "t.json", TREE)), "--out", str(tmp / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("is build None, not 100", done.stderr)

    def test_a_build_that_is_not_digits_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            done = reel("--build", "../100", "--out", str(Path(tmp) / "out"), "--dry-run")
            self.assertEqual(done.returncode, 1)
            self.assertIn("--build must be digits", done.stderr)

    def test_a_truncated_listing_stops_the_build_unless_allowed(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            args = ["--build", "100", "--notes", str(write(tmp / "n.json", NOTES)), "--allow-unsigned",
                    "--tree", str(write(tmp / "t.json", {**TREE, "truncated": True})),
                    "--out", str(tmp / "out"), "--dry-run"]
            done = reel(*args)
            self.assertEqual(done.returncode, 1)
            self.assertIn("--allow-truncated", done.stderr)
            done = reel(*args, "--allow-truncated")
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertTrue(json.loads((tmp / "out/reel.json").read_text())["treeTruncated"])


class ListingTests(unittest.TestCase):
    def test_the_listing_reads_only_the_wanted_folders_never_the_whole_branch(self):
        # Runs 47165552366, 47179796371, 47184506219: the branch's recursive listing passed GitHub's
        # 10 s limit (HTTP 500, "unexpected end of JSON input"), so every reel failed.
        spec = importlib.util.spec_from_file_location("media_reel_listing", SCRIPT)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        top = {"truncated": False, "tree": [
            {"path": ".cmux-pr-media-retention.json", "type": "blob", "sha": "r"},
            {"path": "11", "type": "tree", "sha": "s11"},
            {"path": "22", "type": "tree", "sha": "s22"},
            {"path": "99", "type": "tree", "sha": "s99"},
            {"path": "nightly-next", "type": "tree", "sha": "snn"},
        ]}
        subtrees = {
            "s11": {"truncated": False, "tree": [{"path": "aaaaaaaa", "type": "tree"},
                                                 {"path": "aaaaaaaa/next-core-after/tour.mp4", "type": "blob"}]},
            "s22": {"truncated": True, "tree": [{"path": "cccccccc/next-core-after/tour.mp4", "type": "blob"}]},
        }
        calls = []

        def gh(args):
            calls.append(args[1])
            self.assertNotIn("pr-media?recursive", args[1])
            if args[1] == "repos/manaflow-ai/cmux/git/trees/pr-media":
                return json.dumps(top)
            return json.dumps(subtrees[args[1].split("/")[-1].split("?")[0]])

        args = module.argparse.Namespace(tree=None, repo="manaflow-ai/cmux")
        with mock.patch.object(module, "gh", side_effect=gh):
            tree = module.load_tree(args, {11, 22, 33})
        self.assertEqual(calls, ["repos/manaflow-ai/cmux/git/trees/pr-media",
                                 "repos/manaflow-ai/cmux/git/trees/s11?recursive=1",
                                 "repos/manaflow-ai/cmux/git/trees/s22?recursive=1"])
        self.assertTrue(tree["truncated"])
        self.assertEqual([n["path"] for n in tree["tree"] if n["type"] == "blob"],
                         ["11/aaaaaaaa/next-core-after/tour.mp4", "22/cccccccc/next-core-after/tour.mp4"])

if __name__ == "__main__":
    unittest.main()
