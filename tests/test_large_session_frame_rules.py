#!/usr/bin/env python3
"""scripts/cmux-next/large_session_frame_rules.py: the judge of the four frame rules, on films made here pixel by
pixel and on fixtures cut from screen recordings of the defects it has to find (no app, no decoder).

The made films say what each rule counts: a blank or wallpaper-only stretch is R1, a third picture, a way back and
chrome that stays behind are R2, a stand-in that is empty, old, partial or elsewhere is R3, and R4 is the refreshes to
the base UI's first changed frame, with the app's stage row beside it. A number that could not be read is None, never
0, and never a pass. `Made` writes films with the shapes of the recorded defects at known counts as the recorder's own
files and judges them by the command. The fixtures cut from the screen recordings themselves (`frame_rules_fixture.py`)
are not in the repository; `Recordings` runs them from the folder CMUX_FRAME_RULES_FIXTURES names, and a recording and
its made twin have to get the same class of verdict.
"""

from __future__ import annotations

import contextlib
import io
import json
import lzma
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts", "cmux-next"))
import frame_rules_fixture as fixture  # noqa: E402
import large_session_frame_rules as rules  # noqa: E402

W, H, STEP = 96, 64, 4
ROWS, COLUMNS = rules.lattice(W, H, STEP)
HEAD = {"width": W, "height": H, "rows": ROWS, "columns": COLUMNS}
R = 1.0 / 60.0
T0 = 100.0
STRIP = {"id": "strip", "px": [0, 0, W, 16], "chrome": True, "grid": [2, 1]}
PAGE = {"id": "content", "px": [0, 16, W, H], "grid": [2, 2]}
LIVE = dict(PAGE, live=True)
DARK, LIGHT = (20, 20, 20, 255), (230, 230, 230, 255)


def text(seed):
    """A picture with ink all over it; another seed is another picture."""
    return lambda x, y: DARK if ((x + 7 * seed) // 3 + (y // 2) * 2) % 3 == 0 else LIGHT


def flat(level):
    return lambda x, y: (level, level, level, 255)


def wallpaper(x, y):
    """A smooth gradient: not one colour, and no ink."""
    return (40 + x, 40 + x, 40 + x, 255)


def scribble(seed):
    """A picture with ink that repeats nowhere, along a line or across lines: a shifted copy of it fits at one
    distance on one axis only."""
    return lambda x, y: DARK if ((x + seed) * (x + seed) // 7 + (y // 2) * (x // 5 + 3) + (y * y) // 11) % 4 == 0 else LIGHT


def shifted(picture, dx=0, dy=0, keep=24):
    """`picture` laid out for another size: its left `keep` pixels in place, the rest moved by (dx, dy) and cut at the
    edge, the ground showing where it was."""
    def pixel(x, y):
        if x < keep:
            return picture(x, y)
        return picture(x - dx, y - dy) if x - dx >= keep and y - dy >= 32 else LIGHT
    return pixel


def left_part(seed, width=30):
    """`text(seed)` in the left `width` pixels of each 48-pixel cell only: a stand-in that is not at its final size."""
    inked = text(seed)
    return lambda x, y: inked(x, y) if x % 48 < width else LIGHT


def halves(top, bottom):
    """One picture in the upper cells of the content, another in the lower ones."""
    return lambda x, y: top(x, y) if y < 40 else bottom(x, y)


def but(picture, at, colour=(0, 0, 255, 255)):
    """`picture` with one pixel of another colour."""
    return lambda x, y: colour if (x, y) == at else picture(x, y)


_BLOBS: dict = {}


BANDS = {2: (0, 16, H), 3: (0, 16, 32, H), 4: (0, 16, 32, 48, H)}


def blob(*pictures) -> bytes:
    """A frame's kept rows, then its kept columns, of one picture per band from the top (BANDS: two bands are the
    strip above y 16 and the content below)."""
    key = pictures
    if key not in _BLOBS:
        tops = BANDS[len(pictures)]
        owner = [next(k for k in range(len(pictures)) if tops[k] <= y < tops[k + 1]) for y in range(H)]

        def pixel(x, y):
            return bytes(pictures[owner[y]](x, y))
        _BLOBS[key] = (b"".join(pixel(x, y) for y in ROWS for x in range(W))
                       + b"".join(pixel(x, y) for x in COLUMNS for y in range(H)))
    return _BLOBS[key]


def film(shots, stored="all", start=T0):
    """A film of one shot (strip picture, content picture) per display refresh, the first at `start`.
    stored "all": every refresh is a frame. "changed": only a refresh that changed is one, and the last (a movie at a
    variable rate). "idle": the same, and the capture says so for every refresh in between."""
    frames, callbacks, previous = [], [], None
    for k, shot in enumerate(shots):
        pixels, t = blob(*shot), start + k * R
        changed = pixels != previous or (stored == "changed" and k == len(shots) - 1)
        if stored == "all" or changed:
            frames.append((t, pixels))
        callbacks.append((t, "complete" if changed else "idle"))
        previous = pixels
    return rules.Film(dict(HEAD), frames, callbacks if stored == "idle" else None, R * 1000.0)


A_STRIP, B_STRIP, A_PAGE, B_PAGE = text(0), text(1), text(2), text(4)
BEFORE, AFTER = (A_STRIP, A_PAGE), (B_STRIP, B_PAGE)
REST = [AFTER] * 12


def stage(sent=T0, wait=0.5, chrome=3.0, ack=40.0, local=True):
    return {"sent_at": sent, "input_wait_ms": wait, "stages_ms": {"chrome": chrome, "ack": ack}, "local_in_turn": local}


def judged(shots, regions=(STRIP, PAGE), marks=(T0,), stored="all", **more):
    return rules.judge(film(shots, stored), list(regions), list(marks), **more)


class Pixels(unittest.TestCase):
    def test_equal_runs_do_not_differ_and_noise_of_a_level_is_none(self):
        a = bytes((100, 100, 100, 255)) * 50
        self.assertEqual(rules.differing(a, a, 2), 0)
        self.assertEqual(rules.differing(a, bytes((101, 100, 99, 255)) * 50, 2), 0)
        self.assertEqual(rules.diff_share(a, bytes((100, 100, 100, 255)) * 49 + bytes((180, 100, 100, 255)), 2), 1 / 50)

    def test_a_flat_colour_is_flat_also_on_a_bucket_edge(self):
        edge = b"".join(bytes((63 + k % 2, 63 + k % 2, 63 + k % 2, 255)) for k in range(200))
        self.assertEqual(rules.flat_share(edge), 1.0)
        inked = b"".join(bytes(text(0)(x, 0)) for x in range(200))
        self.assertLess(rules.flat_share(inked), 0.8)
        self.assertEqual(rules.flat_share(b""), 1.0)

    def test_ink_is_in_text_and_not_in_a_gradient(self):
        inked = [b"".join(bytes(text(0)(x, 0)) for x in range(60))]
        smooth = [b"".join(bytes(wallpaper(x, 0)) for x in range(60))]
        self.assertGreater(rules.ink(inked), 0.3)
        self.assertLess(rules.ink(smooth), 0.05)
        self.assertEqual(rules.ink([bytes(LIGHT) * 60]), 0.0)
        self.assertEqual(rules.ink([bytes(LIGHT)]), 0.0)

    def test_extent_is_where_the_ink_lies(self):
        row = b"".join(bytes(DARK if 20 <= x < 30 else LIGHT) for x in range(60))
        x0, x1, y0, y1 = rules.extent([row], [100], [0])
        self.assertTrue(116 <= x0 <= 120 and 130 <= x1 <= 134, (x0, x1))
        self.assertEqual((y0, y1), (None, None))
        self.assertEqual(rules.extent([bytes(LIGHT) * 60], [0], [1]), [None, None, None, None])


class Files(unittest.TestCase):
    def test_a_scan_is_read_back_whole_frames_only_oldest_first_and_through_xz(self):
        frames = [(T0 + R, blob(*AFTER)), (T0, blob(*BEFORE))]
        data = json.dumps(HEAD).encode() + b"\n" + b"".join(struct.pack("<d", t) + pixels for t, pixels in frames)
        with tempfile.TemporaryDirectory() as folder:
            plain, packed = os.path.join(folder, "a.mov.scan"), os.path.join(folder, "b.scan.xz")
            with open(plain, "wb") as handle:
                handle.write(data + b"cut off in the middle of a frame")
            with lzma.open(packed, "wb") as handle:
                handle.write(data)
            with open(os.path.join(folder, "a.mov.frames.json"), "w") as handle:
                json.dump({"frames": [[T0, "complete"], [T0 + R, "complete"], [T0 + 2 * R, "idle"], [0, "idle"]]}, handle)
            head, read = rules.read_scan(plain)
            self.assertEqual((head, read), (HEAD, sorted(frames)))
            self.assertEqual(rules.read_scan(packed)[1], sorted(frames))
            taken = rules.load_film(os.path.join(folder, "a.mov"))
            self.assertEqual((len(taken.ticks), taken.idle, taken.tolerance), (3, True, rules.EXACT))
            self.assertEqual((len(rules.load_film(packed).ticks), rules.load_film(packed).idle), (2, False))
            self.assertEqual(rules.read_callbacks(os.path.join(folder, "none.json")), [])

    def test_a_tick_shows_the_last_frame_at_or_before_it_and_stays_its_refreshes(self):
        taken = film([BEFORE, BEFORE, AFTER, AFTER, AFTER, BEFORE], stored="idle")
        self.assertEqual([index for _, index in taken.ticks], [0, 0, 1, 1, 1, 2])
        sparse = film([BEFORE, BEFORE, AFTER, AFTER, AFTER, BEFORE], stored="changed")
        self.assertEqual([sparse.slots(i) for i in range(len(sparse.ticks))], [2, 3, 1])
        self.assertAlmostEqual(rules.Film(dict(HEAD), sparse.frames + [(T0 + 6 * R, blob(*AFTER))]).refresh_ms, R * 1000, 3)
        self.assertEqual(rules.frame_at(sparse, T0 + 3.5 * R), blob(*AFTER))
        with self.assertRaises(ValueError):
            rules.frame_at(sparse, T0 - 1)

    def test_the_lattice_keeps_one_line_a_step_the_ones_asked_for_and_fits_a_budget(self):
        rows, columns = rules.lattice(20, 12, 4, rows=(5, 99), columns=(0,))
        self.assertEqual((rows, columns), ([2, 5, 6, 10], [0, 2, 6, 10, 14, 18]))
        wide = rules.lattice(1000, 800, 4)
        tight = rules.lattice(1000, 800, 4, budget=2_000_000, seconds=1.0)
        self.assertLess(len(tight[0]), len(wide[0]))
        record = 8 + 4 * (len(tight[0]) * 1000 + len(tight[1]) * 800)
        self.assertLessEqual(record * 60, 2_000_000)

    def test_cells_hold_the_kept_lines_that_cross_them(self):
        cells = rules.cells_of(HEAD, (0, 16, W, H), (2, 2))
        self.assertEqual([cell["rect"] for cell in cells][:2], [(3, 19, 45, 37), (51, 19, 93, 37)])
        self.assertEqual(cells[0]["pixels"], 4 * 42 + 10 * 18)
        self.assertEqual(set(cells[0]["axes"]), {0, 1})
        self.assertEqual(rules.cells_of(HEAD, (0, 0, W, 6), (1, 1))[0]["pixels"], 0)
        self.assertEqual(rules.region_rect({"rect": [10, 20, 30, 40]}, 2.0), (20, 40, 80, 120))
        self.assertEqual(rules.region_rect({"px": [1, 2, 3, 4], "rect": [9, 9, 9, 9]}, 2.0), (1, 2, 3, 4))


class Rules(unittest.TestCase):
    def test_an_action_that_is_there_in_the_next_frame_meets_every_bar(self):
        got = judged([BEFORE, *REST], stages=[stage()], input_path="NSEvent")
        self.assertEqual([got[rule]["frames"] for rule in ("R1", "R2", "R3")], [0, 0, 0])
        self.assertEqual(got["R3"]["moved"], 0)
        r4 = got["R4"]
        self.assertEqual((r4["frames_to_base_ui"], r4["frames_to_first_chrome"], r4["frames_to_first_change"]), (1, 1, 1))
        self.assertEqual((r4["bar_frames"], r4["two_frames"], r4["wrong_before_answer"]), (1, 1, 0))
        self.assertEqual((r4["next_frame"], r4["one_frame"], r4["before_reply"], r4["local_in_turn"], r4["chrome_before_ack"]),
                         (True, 1, True, True, True))
        self.assertEqual((r4["offset_ms"], r4["input_path"], r4["regions"]), (13.2, "NSEvent", ["strip", "content"]))
        self.assertEqual(got["regions"]["content"]["timeline"], "A12")
        self.assertEqual((got["regions"]["content"]["lag_first"], got["regions"]["content"]["lag_final"]), (0, 0))
        self.assertEqual(got["regions"]["content"]["kind"], "static")
        self.assertIs(got["pass"], True)
        self.assertEqual(rules.verdict(got), "R1 0 (0 ms) | R2 0 (0 ms) | R3 0, 0 moved | R4 1 frames, before the reply")

    def test_without_the_apps_stage_row_the_reply_is_not_read_and_that_is_no_pass(self):
        got = judged([BEFORE, *REST])
        self.assertEqual((got["R4"]["frames_to_base_ui"], got["R4"]["before_reply"], got["R4"]["offset_ms"]), (1, None, None))
        self.assertIsNone(rules.bar(got["R4"]))
        self.assertIsNone(got["pass"])

    def test_a_blank_page_is_r1_for_every_refresh_it_stays_and_r3_where_the_content_is_the_apps_own(self):
        shots = [BEFORE, (B_STRIP, flat(0)), (B_STRIP, flat(0)), (B_STRIP, flat(0)), *REST]
        got = judged(shots)
        self.assertEqual((got["R1"]["frames"], got["R1"]["ms"], got["R1"]["stored"], got["R1"]["regions"]), (3, 50.0, 3, ["content"]))
        self.assertEqual(got["R1"]["ranges_ms"], [[16.7, 66.7]])
        self.assertEqual(got["R1"]["cells"], {"content": [0, 1, 2, 3]})
        self.assertEqual((got["R3"]["frames"], got["R3"]["empty"], got["R2"]["frames"]), (3, 3, 0))
        self.assertEqual(got["regions"]["content"]["timeline"], "#3 A12")
        self.assertIs(got["pass"], False)
        live = judged(shots, regions=(STRIP, LIVE))
        self.assertEqual((live["R1"]["frames"], live["R3"]["frames"], live["regions"]["content"]["kind"]), (3, 0, "live"))

    def test_a_picture_that_stayed_three_refreshes_counts_three_also_when_it_was_stored_once(self):
        shots = [BEFORE, BEFORE, (B_STRIP, flat(0)), (B_STRIP, flat(0)), (B_STRIP, flat(0)), *REST]
        for stored in ("changed", "idle"):
            got = judged(shots, marks=(T0 + R,), stored=stored)
            self.assertEqual((got["R1"]["frames"], got["R1"]["stored"]), (3, 1), stored)
            self.assertEqual(got["film"]["stored"], 3 if stored == "changed" else 2, stored)
            self.assertEqual((got["film"]["refreshes"], got["film"]["idle_reported"]), (15, stored == "idle"), stored)
            self.assertEqual(got["regions"]["content"]["timeline"], "#3 A12", stored)

    def test_wallpaper_where_the_page_belongs_is_r1(self):
        got = judged([BEFORE, *[(B_STRIP, wallpaper)] * 4, *REST], regions=(STRIP, LIVE))
        self.assertEqual((got["R1"]["frames"], got["R2"]["frames"], got["regions"]["content"]["timeline"]), (4, 0, "_4 A12"))

    def test_a_third_picture_is_r2_unless_the_app_says_an_animation_of_that_region_runs(self):
        shots = [BEFORE, (B_STRIP, text(7)), (B_STRIP, text(7)), *REST]
        got = judged(shots, regions=(STRIP, LIVE))
        self.assertEqual((got["R2"]["frames"], got["R2"]["designed"], got["R1"]["frames"]), (2, 0, 0))
        self.assertEqual(got["regions"]["content"]["timeline"], "x2 A12")
        span = {"t0": T0 + R, "t1": T0 + 2 * R, "regions": ["content"]}
        told = judged(shots, regions=(STRIP, LIVE), spans=[span])
        self.assertEqual((told["R2"]["frames"], told["R2"]["designed"], told["regions"]["content"]["timeline"]), (0, 2, "~2 A12"))
        other = judged(shots, regions=(STRIP, LIVE), spans=[dict(span, regions=["strip"])])
        self.assertEqual(other["R2"]["frames"], 2)

    def test_a_blank_frame_inside_an_animation_is_still_r1(self):
        span = {"t0": T0, "t1": T0 + 3 * R}
        got = judged([BEFORE, (B_STRIP, flat(0)), *REST], spans=[span])
        self.assertEqual((got["R1"]["frames"], got["R2"]["designed"]), (1, 0))

    def test_a_strip_cell_a_tab_slid_out_of_is_the_tween_when_the_app_reports_one(self):
        shots = [BEFORE, (flat(230), B_PAGE), (flat(230), B_PAGE), *REST]
        self.assertEqual(judged(shots)["R1"]["frames"], 2)
        got = judged(shots, spans=[{"t0": T0, "t1": T0 + 3 * R, "regions": ["strip"]}])
        self.assertEqual((got["R1"]["frames"], got["R2"]["frames"], got["R2"]["designed"], got["regions"]["strip"]["timeline"]),
                         (0, 0, 2, "~2 A12"))

    def test_going_back_to_the_before_picture_is_r2(self):
        got = judged([BEFORE, AFTER, AFTER, (B_STRIP, A_PAGE), (B_STRIP, A_PAGE), *REST], regions=(STRIP, LIVE))
        self.assertEqual((got["R2"]["frames"], got["R2"]["regress"], got["regions"]["content"]["timeline"]), (2, 2, "A2 r2 A12"))

    def test_chrome_that_still_shows_the_before_state_after_the_page_left_is_stale(self):
        shots = [BEFORE, *[(A_STRIP, B_PAGE)] * 3, *REST]
        got = judged(shots, regions=(STRIP, LIVE))
        self.assertEqual((got["R2"]["frames"], got["R2"]["stale"], got["R2"]["regions"]), (3, 3, ["strip"]))
        self.assertEqual((got["regions"]["strip"]["stale"], got["regions"]["strip"]["lag_first"]), (3, 3))
        r4 = got["R4"]
        self.assertEqual((r4["frames_to_first_change"], r4["frames_to_first_chrome"], r4["frames_to_base_ui"]), (1, 4, 4))
        self.assertEqual((r4["next_frame"], r4["wrong_before_answer"]), (False, 3))
        self.assertIs(got["pass"], False)
        told = judged(shots, regions=(STRIP, LIVE), spans=[{"t0": T0, "t1": T0 + 4 * R, "regions": ["strip"]}])
        self.assertEqual(told["R2"]["stale"], 0)

    def test_the_apps_own_page_is_final_at_once_neither_the_previous_one_nor_a_part(self):
        partial = halves(B_PAGE, A_PAGE)
        shots = [BEFORE, *[(B_STRIP, A_PAGE)] * 3, *[(B_STRIP, partial)] * 2, *REST]
        got = judged(shots)
        self.assertEqual((got["R3"]["frames"], got["R3"]["previous"], got["R3"]["partial"], got["R3"]["empty"]), (5, 3, 2, 0))
        self.assertEqual((got["R1"]["frames"], got["R2"]["frames"]), (0, 0))
        page = got["regions"]["content"]
        self.assertEqual((page["timeline"], page["lag_first"], page["lag_final"]), ("B3 p2 A12", 3, 5))
        self.assertEqual(got["R3"]["cells"], {"content": [2, 3]})
        self.assertIs(got["pass"], False)
        live = judged(shots, regions=(STRIP, LIVE))
        self.assertEqual((live["R3"]["frames"], live["pass"]), (0, None))

    def test_a_page_with_the_same_picture_before_and_after_that_is_emptied_on_the_way_showed_the_previous_one(self):
        same = (B_STRIP, A_PAGE)
        got = judged([BEFORE, *[same] * 4, *[(B_STRIP, flat(0))] * 2, *[same] * 12])
        self.assertEqual((got["R3"]["previous"], got["R3"]["empty"], got["R3"]["frames"], got["R1"]["frames"]), (4, 2, 6, 2))
        self.assertEqual(got["regions"]["content"]["timeline"], "A4 #2 A12")
        untouched = judged([BEFORE, *[same] * 12])
        self.assertEqual((untouched["R3"]["frames"], untouched["regions"]["content"]["changing"]), (0, 0))

    def test_where_pixels_cannot_tell_the_previous_page_the_app_says_it_or_it_is_not_readable(self):
        same = (B_STRIP, A_PAGE)
        shots = [BEFORE, *[same] * 12]
        page = dict(PAGE, replaced=True)
        blind = judged(shots, regions=(STRIP, page), stages=[stage()])
        self.assertIn("previous not decidable from pixels: content", blind["error"])
        self.assertEqual((blind["R3"]["undecided"], blind["R3"]["previous"], blind["regions"]["content"]["previous_from"], blind["pass"]),
                         (["content"], 0, None, None))
        told = judged(shots, regions=(STRIP, page), stages=[stage()], previous={"content": [[T0 + R, T0 + 3 * R]]})
        self.assertEqual((told["R3"]["previous"], told["R3"]["frames"], told["regions"]["content"]["previous_from"], told["pass"]),
                         (3, 3, "app", False))
        self.assertNotIn("error", told)
        clean = judged(shots, regions=(STRIP, page), stages=[stage()], previous={"content": []})
        self.assertEqual((clean["R3"]["frames"], clean["R3"]["undecided"], clean["pass"]), (0, [], True))
        self.assertEqual(judged(shots)["regions"]["content"]["previous_from"], None)
        self.assertEqual(judged([BEFORE, *REST])["regions"]["content"]["previous_from"], "pixels")

    def test_padding_beside_a_held_picture_is_designed_only_when_the_span_says_padded(self):
        shots = [BEFORE, *[(B_STRIP, flat(0))] * 2, *REST]
        span = {"t0": T0, "t1": T0 + 3 * R, "regions": ["content"]}
        self.assertEqual(judged(shots, regions=(STRIP, LIVE), spans=[span])["R1"]["frames"], 2)
        held = judged(shots, regions=(STRIP, LIVE), spans=[dict(span, padded=True)])
        self.assertEqual((held["R1"]["frames"], held["R2"]["designed"], held["regions"]["content"]["timeline"]), (0, 2, "~2 A12"))

    def test_a_page_placed_for_another_size_is_wrong_size_and_not_an_empty_page(self):
        page, wide = scribble(3), dict(band("content", 1, 2), grid=[4, 1])
        shots = [(A_STRIP, A_PAGE), *[(B_STRIP, shifted(page, 30))] * 5, *[(B_STRIP, page)] * 12]
        got = rules.judge(film(shots), [STRIP, wide], [T0])
        self.assertEqual((got["R1"]["frames"], got["R3"]["wrong_size"], got["R3"]["empty"], got["R3"]["partial"]), (0, 5, 0, 0))
        self.assertEqual((got["R2"]["frames"], got["R3"]["frames"], got["R3"]["cells"]), (5, 5, {"content": [1, 2, 3]}))
        region = got["regions"]["content"]
        self.assertEqual((region["shift_px"], region["wrong_size"], region["timeline"]), ([30, 0], 5, "w5 A12"))
        self.assertEqual((got["R4"]["frames_to_first_chrome"], got["R4"]["frames_to_base_ui"]), (1, 6))
        down = rules.judge(film([(A_STRIP, A_PAGE), *[(B_STRIP, shifted(page, 0, 9, keep=0))] * 3, *[(B_STRIP, page)] * 12]),
                           [STRIP, dict(band("content", 1, 2), grid=[1, 4])], [T0])
        self.assertEqual((down["regions"]["content"]["shift_px"], down["R3"]["wrong_size"], down["R1"]["frames"]), ([0, 9], 3, 0))
        gone = lambda x, y: page(x, y) if x < 24 else LIGHT  # noqa: E731
        emptied = rules.judge(film([(A_STRIP, A_PAGE), *[(B_STRIP, gone)] * 5, *[(B_STRIP, page)] * 12]), [STRIP, wide], [T0])
        self.assertEqual((emptied["R1"]["frames"], emptied["R1"]["part"], emptied["R3"]["wrong_size"], emptied["R3"]["empty"]), (5, 5, 0, 5))
        self.assertIsNone(emptied["regions"]["content"]["shift_px"])
        dots = lambda x, y: DARK if (x * 7 + y * 13) % 31 == 0 else LIGHT  # noqa: E731
        other = lambda x, y: page(x, y) if x < 24 else (LIGHT if x < 48 else dots(x, y))  # noqa: E731
        third = rules.judge(film([(A_STRIP, A_PAGE), *[(B_STRIP, other)] * 5, *[(B_STRIP, page)] * 12]), [STRIP, wide], [T0])
        self.assertEqual((third["R3"]["wrong_size"], third["R1"]["frames"]), (0, 5))

    def test_displaced_finds_the_one_shift_that_explains_the_ink(self):
        page = scribble(3)
        spans = rules.cells_of(HEAD, (0, 16, W, H), (1, 1), 0)[0]

        def lines(picture):
            return rules._lines(blob(A_STRIP, picture), spans["spans"], spans["axes"])
        home = lines(page)
        self.assertEqual(rules.displaced(lines(shifted(page, 30)), home), [30, 0])
        self.assertEqual(rules.displaced(lines(shifted(page, -11, keep=0)), home), [-11, 0])
        self.assertEqual(rules.displaced(lines(shifted(page, 0, 9, keep=0)), home), [0, 9])
        for picture in (page, flat(230), wallpaper, lambda x, y: DARK if (x * 7 + y * 13) % 31 == 0 else LIGHT, shifted(page, 2)):
            self.assertIsNone(rules.displaced(lines(picture), home))

    def test_a_stand_in_at_another_size_than_the_real_thing_has_moved(self):
        got = judged([BEFORE, *[(B_STRIP, left_part(4))] * 2, *REST])
        self.assertEqual((got["R3"]["moved"], got["R3"]["moved_regions"], got["regions"]["content"]["moved"]), (2, ["content"], 2))
        self.assertEqual((got["R1"]["frames"], got["R2"]["frames"], got["R3"]["partial"]), (0, 2, 2))
        self.assertIs(got["pass"], False)

    def test_one_pixel_is_forgiven_unless_the_region_is_strict(self):
        near = but(B_PAGE, (11, 22))
        shots = [BEFORE, (B_STRIP, near), *REST]
        self.assertEqual(judged(shots)["R2"]["frames"], 0)
        strict = judged(shots, regions=(STRIP, dict(PAGE, strict=True)))
        self.assertEqual((strict["R2"]["frames"], strict["R3"]["partial"], strict["R2"]["cells"]), (1, 1, {"content": [0]}))

    def test_a_cell_that_changes_by_itself_is_found_on_the_control_film_and_left_out(self):
        blink = but(A_PAGE, (10, 22))
        control = rules.still(film([BEFORE, (A_STRIP, blink), BEFORE, (A_STRIP, blink), BEFORE]), [STRIP, PAGE])
        self.assertEqual((control["noise"], control["cells"], control["changed"]), (frozenset({("content", 0)}), 6, {"content": 1}))
        self.assertEqual((control["R1"], control["R2"]), (0, 2))
        quiet = rules.still(film([BEFORE] * 5), [STRIP, PAGE])
        self.assertEqual((quiet["noise"], quiet["R1"], quiet["R2"], quiet["R3"], quiet["first_change_ms"]), (frozenset(), 0, 0, 0, None))
        self.assertIsNotNone(rules.still(film([BEFORE]), [PAGE])["error"])
        shots = [BEFORE, (B_STRIP, but(B_PAGE, (10, 22))), *REST]
        self.assertEqual(judged(shots)["R2"]["frames"], 1)
        masked = judged(shots, noise=control["noise"])
        self.assertEqual((masked["R2"]["frames"], masked["regions"]["content"]["masked"], masked["regions"]["content"]["cells"]), (0, 1, 3))

    def test_a_rect_that_leaves_its_path_is_r2_on_the_frame_that_showed_it(self):
        before, after = {"pane": [0, 0, 100, 50]}, {"pane": [0, 0, 100, 100], "new": [0, 100, 100, 100]}
        samples = [(T0 + R, {"pane": [0, 0, 100, 70], "new": [0, 140, 100, 60]}),
                   (T0 + 2 * R, {"pane": [0, 0, 100, 120], "new": [0, 120, 100, 80]}),
                   (T0 + 3 * R, {"pane": [0, 0, 100, 60], "new": [0, 100, 100, 100], "gone": [0, 0, 1, 1]})]
        path = rules.off_path(samples, before, after)
        self.assertEqual([(round(t - T0, 4), name, axis) for t, name, axis, _ in path["frames"]],
                         [(round(2 * R, 4), "pane", "h"), (round(3 * R, 4), "pane", "h")])
        self.assertEqual((path["ids"], path["worst"]), (["pane"], 20.0))
        self.assertEqual(rules.off_path(samples[:1], before, after)["frames"], [])
        got = judged([BEFORE, *REST], geometry={"content": path})
        self.assertEqual((got["R2"]["frames"], got["R2"]["off_path"], got["regions"]["content"]["off_path"]), (2, 2, 2))
        self.assertEqual((got["regions"]["content"]["method"], got["regions"]["strip"]["method"]), ("geometry+pixels", "pixels"))


class BaseUI(unittest.TestCase):
    def test_three_refreshes_to_the_base_ui_is_over_the_bar(self):
        got = judged([BEFORE, BEFORE, BEFORE, *REST], stages=[stage(ack=80.0)])
        r4 = got["R4"]
        self.assertEqual((r4["frames_to_base_ui"], r4["ms_to_base_ui"], r4["next_frame"], r4["one_frame"]), (3, 50.0, False, 0))
        self.assertEqual((r4["before_reply"], rules.bar(r4), got["pass"]), (True, False, False))
        two = judged([BEFORE, BEFORE, *REST], stages=[stage()])
        self.assertEqual((two["R4"]["frames_to_base_ui"], two["R4"]["next_frame"], two["R4"]["one_frame"], two["R4"]["two_frames"]),
                         (2, False, 0, 1))
        self.assertIs(two["pass"], False)
        loose = judged([BEFORE, BEFORE, *REST], stages=[stage()], next_frame=2)
        self.assertEqual((loose["R4"]["next_frame"], loose["R4"]["bar_frames"], loose["pass"]), (True, 2, True))

    def test_an_emptied_page_is_no_answer_and_the_first_changes_are_printed_beside_it(self):
        shots = [BEFORE, *[(A_STRIP, flat(0))] * 2, *[(B_STRIP, flat(0))] * 3, *REST]
        r4 = judged(shots, stages=[stage(ack=200.0)])["R4"]
        self.assertEqual((r4["frames_to_first_change"], r4["frames_to_first_chrome"], r4["frames_to_base_ui"]), (1, 1, 6))
        self.assertEqual((r4["wrong_before_answer"], r4["next_frame"], r4["before_reply"]), (5, False, True))
        live = judged(shots, regions=(STRIP, LIVE))["R4"]
        self.assertEqual((live["frames_to_first_change"], live["frames_to_first_chrome"], live["frames_to_base_ui"]), (1, 3, 3))
        never = judged([BEFORE, *[(B_STRIP, A_PAGE)] * 12], regions=(STRIP, dict(PAGE, base_ui=True)))["R4"]
        self.assertEqual((never["frames_to_base_ui"], never["frames_to_first_chrome"], never["wrong_before_answer"]), (None, None, None))
        self.assertIn("never answered this key: content", never["error"])

    def test_a_frame_after_the_reply_or_chrome_outside_the_keys_turn_fails_whatever_the_film_shows(self):
        late = judged([BEFORE, *REST], stages=[stage(ack=5.0)])["R4"]
        self.assertEqual((late["next_frame"], late["before_reply"], late["chrome_before_ack"], rules.bar(late)), (True, False, True, False))
        self.assertEqual(late["per_key"][0]["reply_ms"], 5.5)
        waited = judged([BEFORE, *REST], stages=[stage(chrome=45.0)])["R4"]
        self.assertEqual((waited["chrome_before_ack"], rules.bar(waited)), (False, False))
        queued = judged([BEFORE, *REST], stages=[stage(local=False)])["R4"]
        self.assertEqual((queued["local_in_turn"], rules.bar(queued)), (False, False))
        unread = judged([BEFORE, *REST], stages=[{"sent_at": T0, "stages_ms": {"chrome": "n/a"}, "local_in_turn": "yes"}])["R4"]
        self.assertEqual((unread["local_in_turn"], unread["chrome_before_ack"], unread["before_reply"], rules.bar(unread)),
                         (None, None, None, None))

    def test_a_region_marked_base_ui_is_the_one_that_is_timed(self):
        shots = [BEFORE, (B_STRIP, A_PAGE), (B_STRIP, A_PAGE), *REST]
        self.assertEqual(judged(shots, regions=(STRIP, LIVE))["R4"]["frames_to_base_ui"], 1)
        marked = judged(shots, regions=(STRIP, dict(LIVE, base_ui=True)))["R4"]
        self.assertEqual((marked["frames_to_base_ui"], marked["regions"], marked["frames_to_first_change"]), (3, ["content"], 1))

    def test_nothing_changing_is_an_error_not_zero_frames(self):
        got = judged([BEFORE] * 14)
        self.assertEqual((got["R4"]["frames_to_base_ui"], got["R1"]["frames"]), (None, 0))
        self.assertIn("no region of the action changes", got["R4"]["error"])
        self.assertIsNone(got["pass"])
        self.assertIn("R4 not read", rules.verdict(got))

    def test_a_burst_is_timed_key_by_key_against_its_rehearsal(self):
        middle = (text(3), text(5))
        shots = [BEFORE, middle, middle, middle, AFTER, *REST]
        marks = (T0, T0 + 3 * R)
        got = rules.judge(film(shots), [STRIP, LIVE], list(marks), between=(blob(*middle),), stages=[stage(), stage(sent=T0 + 3 * R)])
        self.assertEqual([(row["key"], row["frames"], row["before_reply"]) for row in got["R4"]["per_key"]], [(1, 1, True), (2, 1, True)])
        self.assertEqual((got["R4"]["frames_to_base_ui"], got["R4"]["one_frame"], got["R4"]["keys"]), (1, 2, 2))
        self.assertEqual((got["R2"]["frames"], got["regions"]["content"]["timeline"]), (0, "m3 A13"))
        self.assertEqual(got["regions"]["content"]["per_key"],
                         [{"key": 1, "first_ms": 16.7, "final_ms": 16.7, "frames_to_first": 1, "frames_to_final": 1},
                          {"key": 2, "first_ms": 16.7, "final_ms": 16.7, "frames_to_first": 1, "frames_to_final": 1}])
        self.assertIs(got["pass"], True)
        alone = rules.judge(film(shots), [STRIP, LIVE], list(marks))
        self.assertEqual((alone["R2"]["frames"], len(alone["R4"]["per_key"])), (3, 1))
        self.assertIn("the first timed", alone["R4"]["note"])


class NotReadable(unittest.TestCase):
    def test_a_film_that_never_comes_to_rest_is_an_error_and_never_a_pass(self):
        got = judged([BEFORE, *[AFTER, (B_STRIP, text(7))] * 6, AFTER])
        self.assertIn("did not come to rest: content", got["error"])
        self.assertEqual((got["film"]["settled"], got["film"]["unsettled"]), (False, ["content"]))
        self.assertIsNot(got["pass"], True)
        short = judged([BEFORE, *[AFTER] * 4])
        self.assertEqual((short["R1"]["frames"], short["pass"]), (0, None))
        self.assertIn("did not come to rest", short["error"])
        self.assertTrue(judged([BEFORE, *[AFTER] * 4], rest_ms=40.0)["film"]["settled"])

    def test_no_frame_before_the_key_or_after_it_or_no_key_is_not_judged(self):
        for got, words in ((judged([BEFORE, *REST], marks=(T0 - 1.0,)), "no frame from before the key"),
                           (judged([BEFORE, *REST], marks=(T0 + 60 * R,)), "no frame after the key"),
                           (judged([BEFORE, *REST], marks=()), "no key time"),
                           (rules.judge(rules.Film(dict(HEAD), [], None, 16.667), [PAGE], [T0]), "holds no frame"),
                           (judged([BEFORE, *REST], regions=({"id": "thin", "px": [0, 0, W, 6]},)), "no region of the action")):
            self.assertIn(words, got["error"])
            self.assertEqual([got[rule] for rule in rules.RULES], [None] * 4)
            self.assertIsNone(got["pass"])
            self.assertIn("not judged", rules.verdict(got))

    def test_a_region_no_kept_line_crosses_is_named_unsampled(self):
        got = judged([BEFORE, *REST], regions=(STRIP, PAGE, {"id": "thin", "px": [0, 0, W, 6], "grid": [1, 1]}))
        self.assertEqual(got["regions"]["thin"], {"method": "none", "cells": 0, "masked": 0, "unsampled": 1})

    def test_a_silence_of_a_capture_that_reports_idle_refreshes_is_blindness(self):
        shots = [BEFORE, AFTER, AFTER, AFTER, *REST]
        whole = film(shots, stored="idle")
        self.assertEqual(rules.judge(whole, [STRIP, PAGE], [T0], stages=[stage()])["film"]["blind_frames"], 0)
        holed = rules.Film(dict(HEAD), whole.frames, [(t, "idle") for t, _ in whole.ticks[:3] + whole.ticks[6:]], R * 1000.0)
        got = rules.judge(holed, [STRIP, PAGE], [T0], stages=[stage()])
        self.assertEqual((got["film"]["blind_frames"], got["R1"]["frames"], got["pass"]), (3, 0, None))

    def test_the_after_picture_can_be_named_when_the_film_goes_on(self):
        shots = [BEFORE, *REST, (B_STRIP, text(7))]
        self.assertFalse(judged(shots)["film"]["settled"])
        got = judged(shots, after=blob(*AFTER), end_s=T0 + 12 * R)
        self.assertEqual((got["film"]["settled"], got["R2"]["frames"]), (True, 0))


class Cases(unittest.TestCase):
    def test_a_case_gives_the_judge_its_words(self):
        middle = (text(3), text(5))
        taken = film([BEFORE, middle, middle, AFTER, *REST, (B_STRIP, text(7))])
        case = {"regions": [STRIP, LIVE], "marks": [T0, T0 + 2 * R], "between_s": [T0 + 2 * R], "after_s": T0 + 5 * R,
                "end_s": T0 + 14 * R, "stages": [stage(), stage(sent=T0 + 2 * R)], "tolerance": "exact", "rest_ms": 100,
                "noise": [["strip", 1]], "title": "two keys", "expect": {"R2.frames": 0}, "extra": {"pool": 3}}
        got = rules.judge_case(taken, case)
        self.assertEqual((got["R2"]["frames"], got["R4"]["frames_to_base_ui"], got["regions"]["strip"]["masked"], got["pass"]), (0, 1, 1, True))
        self.assertEqual(got["extra"], {"pool": 3})
        self.assertIs(rules.judge_case(taken, dict(case, marks=[T0, T0 + R], next_frame=2))["pass"], True)
        self.assertIs(rules.judge_case(taken, dict(case, marks=[T0, T0 + R]))["pass"], False)
        self.assertIn("does not know: keys", rules.judge_case(taken, dict(case, keys=[]))["error"])
        self.assertIn("holds no frame at", rules.judge_case(taken, dict(case, after_s=T0 - 5))["error"])
        self.assertIn("missing.scan", rules.judge_case(taken, dict(case, between_s=[["missing.scan", 1.0]]))["error"])
        control = rules.judge_case(film([BEFORE] * 6), {"regions": [STRIP, PAGE], "still": True})
        self.assertEqual((control["noise"], control["R2"], control["pass"]), ([], 0, True))
        moving = rules.judge_case(film([BEFORE, AFTER, BEFORE]), {"regions": [STRIP, PAGE], "still": True, "start_s": T0})
        self.assertEqual((len(moving["noise"]), moving["pass"]), (6, False))

    def test_what_a_case_expects_is_held_against_its_result(self):
        result = {"R1": {"frames": 7, "ms": 116.7}, "pass": False, "regions": {"a:b": {"timeline": "B1 A2"}}, "noise": [], "R4": None}
        self.assertEqual(rules.expected(result, {"R1.frames": 7, "R1.ms": [116, 117], "pass": False, "noise": [],
                                                 "regions.a:b.timeline": "B1 A2", "R4": None, "R1.ms ": None}),
                         ["R1.ms : expected None, found None"][:0])
        self.assertEqual(rules.expected(result, {"R1.frames": 8, "R1.ms": [0, 100], "pass": 0, "R4.frames": 1, "R1.none": None}),
                         ["R1.frames: expected 8, found 7", "R1.ms: expected [0, 100], found 116.7",
                          "pass: expected 0, found False", "R4.frames: expected 1, found None"])
        self.assertEqual(rules.expected(result, None), [])


# ----- made recordings: the shapes of the recorded defects, at counts chosen here


def band(name, k, bands, **more):
    return dict({"id": name, "px": [0, BANDS[bands][k], W, BANDS[bands][k + 1]], "grid": [2, 1]}, **more)


def made() -> dict:
    """{case name: (shots, case)}: one made film per shape a recording showed (a page emptied under a kept tab, a
    stale address row, a black band in the neighbour, a blank between two closes, wallpaper where a page belongs, a
    page laid out for another size, the previous page under a new tab, a strip tween with and without the app's span),
    the control, and a clean action.
    Every case says what its film holds in `expect`, in display refreshes."""
    s0, s1, a0, a1, c0, c1, n0, n1, mid = (text(k) for k in range(9))
    black, tween = flat(0), left_part(1)
    gap = lambda x, y: LIGHT if x < 48 else s1(x, y)  # noqa: E731
    part = lambda x, y: c1(x, y) if x < 48 else mid(x, y)  # noqa: E731
    two = [band("strip", 0, 2, chrome=True), band("content", 1, 2)]
    three = [band("strip", 0, 3, chrome=True), band("address", 1, 3, chrome=True)]
    live3, page3 = three + [band("content", 2, 3, live=True)], three + [band("page", 2, 3)]
    panes = [band("neighbour:content", 0, 4, live=True), band("closing:strip", 1, 4, chrome=True),
             band("closing:address", 2, 4, chrome=True), band("closing:content", 3, 4, live=True)]
    out = {}

    def case(name, shots, regions, expect, **more):
        out[name] = (shots, dict({"film": name + ".scan", "regions": regions, "marks": [T0], "expect": expect}, **more))

    case("last_tab_close",
         [(n0, s0, a0, c0), *[(n0, s0, a0, black)] * 8, *[(n0, s0, a1, c1)] * 8, *[(mid, s1, a1, c1)] * 3,
          *[(black, s1, a1, c1)] * 20, *[(n1, s1, a1, c1)] * 12], panes,
         {"regions.closing:content.R1": 8, "regions.closing:address.stale": 8, "regions.closing:strip.stale": 16,
          "regions.neighbour:content.R1": 20, "regions.neighbour:content.timeline": "B16 x3 #20 A12",
          "R1.frames": 28, "R2.frames": 19, "R2.stale": 16, "R3.frames": 0, "R4.frames_to_first_change": 1,
          "R4.frames_to_first_chrome": 9, "R4.frames_to_base_ui": 17, "R4.wrong_before_answer": 16,
          "R4.next_frame": False, "film.settled": True, "pass": False})
    case("close_twice",
         [(s0, a0, c0), *[(tween, mid, black)] * 5, *[(mid, mid, mid)] * 2, *[(tween, a1, black)] * 2, *[(s1, a1, c1)] * 12],
         live3,
         {"regions.content.R1": 7, "regions.content.timeline": "#5 m2 #2 A12", "R1.ranges_ms": [[16.7, 100.0], [133.3, 166.7]],
          "R1.frames": 7, "R2.frames": 7, "R3.frames": 0, "R4.keys": 2, "R4.frames_to_base_ui": 3, "R4.next_frame": False,
          "regions.address.timeline": "m7 A14", "pass": False},
         marks=[T0, T0 + 7 * R], between_s=[T0 + 6 * R])
    case("reopen", [(s0, a0, c0), *[(s0, a0, c0)] * 3, *[(tween, a1, wallpaper)] * 10, *[(s1, a1, c1)] * 12], live3,
         {"regions.content.R1": 10, "regions.content.timeline": "B3 _10 A12", "R1.ms": 166.7, "R2.frames": 10,
          "R3.frames": 0, "R4.frames_to_base_ui": 4, "R4.next_frame": False, "pass": False})
    laid = scribble(3)
    case("settings_wrong_size", [(s0, c0), (s0, c0), *[(s1, shifted(laid, 30))] * 5, *[(s1, laid)] * 12],
         [two[0], dict(two[1], grid=[4, 1])],
         {"R1.frames": 0, "R2.frames": 5, "R3.frames": 5, "R3.wrong_size": 5, "R3.empty": 0, "R3.partial": 0,
          "regions.content.shift_px": [30, 0], "regions.content.timeline": "B1 w5 A12", "R4.frames_to_first_chrome": 2,
          "R4.frames_to_base_ui": 7, "pass": False})
    case("static_page_empty", [(s0, c0), (s0, c0), *[(tween, wallpaper)] * 5, *[(s1, c1)] * 12], two,
         {"R1.frames": 5, "R1.ms": 83.3, "R3.frames": 5, "R3.empty": 5, "R2.frames": 5, "regions.content.kind": "static",
          "regions.content.timeline": "B1 _5 A12", "regions.content.lag_final": 5, "R4.frames_to_first_chrome": 2,
          "R4.frames_to_base_ui": 7, "R4.wrong_before_answer": 5, "pass": False})
    close = [(s0, c0), (s0, c0), *[(tween, c1)] * 8, *[(s1, c1)] * 12]
    case("settings_close", close, two,
         {"R1.frames": 0, "R2.frames": 8, "R2.designed": 0, "R3.frames": 0, "R3.moved": 8, "regions.content.timeline": "B1 A20",
          "regions.content.lag_final": 0, "regions.strip.timeline": "B1 x8 A12", "R4.frames_to_base_ui": 2, "pass": False})
    case("settings_close_tween_reported", close, two,
         {"R1.frames": 0, "R2.frames": 0, "R2.designed": 8, "R3.frames": 0, "R3.moved": 0, "regions.strip.timeline": "B1 ~8 A12",
          "R4.frames_to_base_ui": 2, "R4.next_frame": False, "R4.before_reply": None, "pass": False},
         spans=[{"t0": T0 + 2 * R, "t1": T0 + 9 * R, "regions": ["strip"]}])
    case("cmd_t_new_tab_page",
         [(s0, a0, c0), *[(s0, a0, c0)] * 11, *[(tween, a0, c0)] * 7, *[(s1, a0, c0)] * 22, *[(s1, a0, black)] * 29,
          *[(s1, a0, c0)] * 12], page3,
         {"regions.page.previous": 29, "regions.page.empty": 29, "regions.page.partial": 0, "regions.page.timeline": "A40 #29 A12",
          "regions.page.previous_from": "the blank that follows", "regions.page.lag_final": 58, "R1.frames": 29,
          "R2.frames": 7, "R3.frames": 58, "R4.frames_to_base_ui": 12, "pass": False})
    case("cmd_t_chat_spare_ready",
         [(s0, a0, c0), *[(s0, a0, c0)] * 2, *[(gap, a1, c1)] * 2, *[(tween, a1, c1)] * 10, *[(s1, a1, c1)] * 12], page3,
         {"regions.page.previous": 0, "regions.page.empty": 0, "regions.page.partial": 0, "regions.page.R3": 0,
          "regions.page.lag_first": 0, "regions.page.lag_final": 0, "regions.address.lag_final": 0, "regions.address.stale": 0,
          "regions.page.timeline": "B2 A24", "regions.strip.timeline": "B2 #2 x10 A12", "R1.frames": 2, "R2.frames": 10,
          "R4.frames_to_base_ui": 3, "R4.wrong_before_answer": 0, "pass": False})
    case("cmd_t_chat_pool_used",
         [(s0, a0, c0), *[(s0, a0, c0)] * 5, *[(s1, a0, c0)] * 30, *[(s1, a1, black)] * 33, *[(s1, a1, part)] * 5,
          *[(s1, a1, c1)] * 12], page3,
         {"regions.page.previous": 30, "regions.page.empty": 33, "regions.page.partial": 5, "regions.page.previous_from": "pixels",
          "regions.page.timeline": "B35 #33 x5 A12", "regions.page.lag_final": 68, "regions.address.stale": 30,
          "regions.address.lag_final": 30, "R1.frames": 33, "R3.frames": 68, "R4.frames_to_first_chrome": 6,
          "R4.frames_to_base_ui": 69, "pass": False})
    case("steady", [(s0, c0)] * 8, two, {"R1": 0, "R2": 0, "R3": 0, "noise": [], "first_change_ms": None, "pass": True},
         still=True, marks=None)
    case("clean", [(s0, a0, c0), *[(s1, a1, c1)] * 12], page3,
         {"R1.frames": 0, "R2.frames": 0, "R3.frames": 0, "R3.moved": 0, "R4.frames_to_base_ui": 1, "R4.one_frame": 1,
          "R4.before_reply": True, "R4.offset_ms": 13.2, "pass": True}, stages=[stage()], input_path="NSEvent")
    for _, described in out.values():
        if described.get("marks") is None:
            del described["marks"]
    return out


def write_made(folder: str) -> dict:
    """The made films as the recorder's .scan files in `folder`, their cases in cases.json beside them."""
    cases = {}
    for name, (shots, case) in made().items():
        taken = film(shots)
        with open(os.path.join(folder, case["film"]), "wb") as handle:
            handle.write(json.dumps(dict(taken.head, refresh_ms=round(R * 1000.0, 4))).encode() + b"\n")
            handle.write(b"".join(struct.pack("<d", t) + pixels for t, pixels in taken.frames))
        cases[name] = case
    with open(os.path.join(folder, "cases.json"), "w", encoding="utf-8") as handle:
        json.dump(cases, handle)
    return cases


def classes(result: dict) -> tuple:
    """What kind of verdict a result is: which of R1, R2, R3 are over 0, whether R4 made its bar, and `pass`."""
    if "noise" in result:
        return ("control", bool(result["R1"] or result["R2"] or result["R3"] or result["noise"]), result["pass"])
    return (result["R1"]["frames"] > 0, result["R2"]["frames"] > 0, result["R3"]["frames"] > 0, result["R4"]["next_frame"], result["pass"])


def run(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = rules.main(list(argv))
    return code, out.getvalue(), err.getvalue()


class Made(unittest.TestCase):
    """Every shape a recording showed, as a film made here at known counts, judged from its files by the command."""

    @classmethod
    def setUpClass(cls):
        cls.folder = tempfile.mkdtemp(prefix="frame-rules-made-")
        cls.cases = write_made(cls.folder)
        cls.results = {}
        for name in cls.cases:
            code, out, err = run(os.path.join(cls.folder, name + ".scan"), "--case", name, "--check")
            cls.results[name] = (code, json.loads(out), err)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.folder, ignore_errors=True)

    def test_every_shape_is_counted_exactly(self):
        self.assertEqual(len(self.cases), 12)
        for name, (code, result, err) in sorted(self.results.items()):
            with self.subTest(case=name):
                self.assertEqual((result["expect"], code), ([], 0), err)

    def test_the_verdict_classes_are_the_ones_the_recordings_get(self):
        got = {name: classes(result) for name, (_, result, _) in self.results.items()}
        self.assertEqual(got, MADE_CLASSES)

    def test_judge_film_case_name_is_one_command(self):
        scan = os.path.join(self.folder, "static_page_empty.scan")
        code, out, err = run(scan, "--case", "static_page_empty")
        self.assertEqual((code, json.loads(out)["R1"]["frames"], json.loads(out)["case"]), (1, 5, "static_page_empty"))
        self.assertIn("static_page_empty: R1 5 (83 ms) content | R2 5 (83 ms) strip | R3 5, 5 moved | R4 7 frames, reply not read", err)
        self.assertEqual(run(os.path.join(self.folder, "clean.scan"), "--case", "clean")[0], 0)
        code, _, err = run(os.path.join(self.folder, "steady.scan"), "--case", "steady")
        self.assertEqual((code, err.strip()), (0, "steady: control: R1 0 R2 0 R3 0, 0 cells change by themselves"))
        code, _, err = run(scan, "--case", "nothing")
        self.assertEqual(code, 2)
        self.assertIn("holds no case 'nothing'; it holds: clean, close_twice, ", err)
        self.assertEqual(run(os.path.join(self.folder, "none.scan"), "--case", "clean")[0], 2)
        mine = os.path.join(self.folder, "mine.json")
        base = self.cases["static_page_empty"]
        with open(mine, "w", encoding="utf-8") as handle:
            json.dump({"wrong": dict(base, expect={"R1.frames": 0}), "unread": dict(base, marks=[T0 - 9], expect=None),
                       "blind": dict(self.cases["cmd_t_new_tab_page"], expect=None, end_s=T0 + 30 * R, rest_ms=0,
                                     regions=[dict(region, replaced=True) for region in self.cases["cmd_t_new_tab_page"]["regions"]])},
                      handle)
        written = os.path.join(self.folder, "out.json")
        code, _, err = run(scan, "--case", "wrong", "--cases", mine, "--check", "--out", written)
        self.assertEqual(code, 1)
        self.assertIn("wrong: R1.frames: expected 0, found 5", err)
        with open(written, encoding="utf-8") as handle:
            self.assertEqual(json.load(handle)["case"], "wrong")
        self.assertEqual(run(scan, "--case", "unread", "--cases", mine)[0], 2)
        self.assertEqual(run(scan, "--case", "unread", "--cases", mine, "--check")[0], 2)
        code, out, err = run(os.path.join(self.folder, "cmd_t_new_tab_page.scan"), "--case", "blind", "--cases", mine)
        self.assertIn("previous not decidable from pixels: page", err)
        self.assertEqual((json.loads(out)["R3"]["undecided"], json.loads(out)["pass"]), (["page"], False))


# What each made case is, as a verdict: (R1 over 0, R2 over 0, R3 over 0, R4 within its bar, pass).
MADE_CLASSES = {
    "last_tab_close": (True, True, False, False, False),
    "close_twice": (True, True, False, False, False),
    "reopen": (True, True, False, False, False),
    "settings_wrong_size": (False, True, True, False, False),
    "static_page_empty": (True, True, True, False, False),
    "settings_close": (False, True, False, False, False),
    "settings_close_tween_reported": (False, False, False, False, False),
    "cmd_t_new_tab_page": (True, True, True, False, False),
    "cmd_t_chat_spare_ready": (True, True, True, False, False),
    "cmd_t_chat_pool_used": (True, True, True, False, False),
    "steady": ("control", False, True),
    "clean": (False, False, False, True, True),
}
# A recorded case whose made twin has another name.
TWINS = {"close_twice_steady": "steady", "settings_steady": "steady", "settings_open_1": "settings_wrong_size",
         "settings_open_2": "settings_wrong_size"}
RECORDED = os.environ.get("CMUX_FRAME_RULES_FIXTURES", "")


@unittest.skipUnless(os.path.isfile(os.path.join(RECORDED, "cases.json")),
                     "the recorded fixtures are not in this tree (they are screen recordings): set "
                     "CMUX_FRAME_RULES_FIXTURES to their folder to run them")
class Recordings(unittest.TestCase):
    """Fixtures cut from screen recordings of the defects (`frame_rules_fixture.py`), kept outside the repository:
    cases.json says which recording, what was counted on it by hand, and the judge has to find the same."""

    @classmethod
    def setUpClass(cls):
        with open(os.path.join(RECORDED, "cases.json"), encoding="utf-8") as handle:
            cls.cases = json.load(handle)
        cls.films = {name: rules.load_film(os.path.join(RECORDED, name)) for name in {case["film"] for case in cls.cases.values()}}
        cls.results = {name: rules.judge_case(cls.films[case["film"]], case, RECORDED) for name, case in cls.cases.items()}

    def test_every_recorded_defect_is_found_with_the_count_read_off_the_recording(self):
        self.assertGreaterEqual(len(self.cases), 13)
        for name, case in sorted(self.cases.items()):
            with self.subTest(case=name):
                self.assertTrue(case.get("expect"), "a fixture case says what the recording showed")
                self.assertEqual(rules.expected(self.results[name], case["expect"]), [])

    def test_a_recording_and_its_made_twin_get_the_same_class_of_verdict(self):
        twins = 0
        for name, result in sorted(self.results.items()):
            twin = TWINS.get(name, name)
            if twin in MADE_CLASSES:
                twins += 1
                with self.subTest(case=name, twin=twin):
                    self.assertEqual(classes(result), MADE_CLASSES[twin])
        self.assertGreaterEqual(twins, 12)

    def test_a_fixture_holds_lines_of_a_scaled_down_film_and_is_judged_at_the_lossy_tolerance(self):
        for name, taken in sorted(self.films.items()):
            with self.subTest(film=name):
                head = taken.head
                self.assertEqual((taken.tolerance, head["tolerance"]), (rules.LOSSY, "lossy"))
                self.assertLessEqual(head["width"], 512)
                self.assertGreaterEqual(min(b - a for a, b in zip(head["rows"], head["rows"][1:])), 5)
                self.assertTrue(all(value & 7 == 0 for value in taken.frames[0][1][:4096]))


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs ffmpeg")
class Cutter(unittest.TestCase):
    def test_a_movie_is_cut_to_lines_at_its_own_frame_times_and_judged_from_the_movie(self):
        with tempfile.TemporaryDirectory() as folder:
            movie = os.path.join(folder, "made.mp4")
            source = "color=c=0x202020:s=256x192:r=60:d=0.5,drawbox=x=0:y=0:w=256:h=192:c=white:t=fill:enable='gte(t,0.25)'"
            made = subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", source, "-pix_fmt", "yuv420p", movie],
                                  capture_output=True, text=True, check=False)
            if made.returncode != 0:
                self.skipTest(f"this ffmpeg makes no test movie: {made.stderr.strip()[:200]}")
            times = fixture.frame_times(movie, 0.0, 0.5)
            self.assertEqual(len(times), 30)
            out = os.path.join(folder, "cut.scan.xz")
            fixture.cut(movie, out, 0.1, 0.4, (0, 0, 256, 192), 128, 6, source="made.mp4")
            taken = rules.load_film(out)
            head = taken.head
            self.assertEqual((head["width"], head["height"], head["tolerance"], head["source"]), (128, 96, "lossy", "made.mp4"))
            self.assertEqual((head["rows"], head["columns"]), tuple(rules.lattice(128, 96, 6)))
            self.assertEqual(len(taken.frames), head["frames"])
            self.assertTrue(17 <= len(taken.frames) <= 19, len(taken.frames))
            region = {"id": "all", "px": [0, 0, 128, 96], "live": True}
            got = rules.judge(taken, [region], [0.2])
            self.assertEqual((got["R1"]["frames"], got["R2"]["frames"], got["R4"]["frames_to_first_change"]), (0, 0, 3))
            cases = os.path.join(folder, "made.cases.json")
            with open(cases, "w", encoding="utf-8") as handle:
                json.dump({"flip": {"regions": [region], "marks": [0.2], "expect": {"R4.frames_to_first_change": 3},
                                    "cut": {"from": 0.1, "to": 0.4, "crop": [0, 0, 256, 192], "width": 128, "step": 6}},
                           "uncut": {"regions": [region], "marks": [0.2]}}, handle)
            self.assertEqual(run(movie, "--case", "flip", "--check")[0], 0)
            self.assertEqual(run(movie, "--case", "uncut")[0], 2)


if __name__ == "__main__":
    unittest.main()
