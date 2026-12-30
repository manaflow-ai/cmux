"""A look's flow, picked from what the change touches.

A look with no --state used to walk the same two screens (a New Tab, Settings) whatever the PR changed, so a fix to
how the composer's box moves when an attachment goes in or out got two pictures of pages it never touched. A flow is
data: scripts/cmux-next/look-flows/NAME.json, one file per flow the look can drive,

    {"name": "composer-attachment", "why": "...", "paths": ["webviews/src/agent-session/acpmux/composer/**"],
     "steps": [nightly_steps steps], "cleanup"?: [steps], "engine"?: "webkit"|"chromium",
     "fakeHarness"?: true | {"id": "claude", "name"?: "..."}}

A flow with a `chat` step names its `fakeHarness`: the capture kit's test agent (it echoes each prompt) takes that
harness id in the copy, since a look host signs in to no model. Without it, chat-snapshot's look on cmux#74932 failed
at its first step with "unknown harness \"claude\"", and its pane reload then had no chat pane to act on.

`paths` are globs over the change's own paths (the plan's `changed`: fork..head); `*` stays inside a folder, `**`
crosses them. The flow with the most matching paths is the look's (ties: the name that sorts first); no match, the
generic walk. The steps run twice, on the NIGHTLY copy before the change goes in and again after, each recorded as a
clip of the copy's window (hot-verify.py Video), so a change in motion shows as two clips and two GIFs.

A step string "${look:fixture}" is the path of a small PNG the look writes for the run (fixture_png): the flow
attaches it to a composer with the app's own Insert Photo action, so nothing of the person's is read.

The files a flow leaves in the look's out/ (hot-verify.py FLOW_DIR):

    flow/before.mp4  flow/after.mp4  the copy's window while the steps ran, before and after the change
    flow/before.gif  flow/after.gif  the same, as a GIF a PR comment shows inline (make_gif; needs ffmpeg)
    flow/before-NAME.png  flow/after-NAME.png  each `shot` step, before and after
"""
from __future__ import annotations

import json
import re
import shutil
import struct
import subprocess
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
FLOW_DIR = HERE / "look-flows"
FIXTURE_TOKEN = "${look:fixture}"
NAME = re.compile(r"[a-z][a-z0-9-]{0,47}")
KEYS = {"name", "why", "paths", "steps", "engine", "cleanup", "fakeHarness"}
ENGINES = ("webkit", "chromium")
# A GIF a comment embeds: GitHub shows an image of up to 10 MB inline; the look keeps its bound under that.
GIF_MAX_BYTES = 9_000_000
GIF_WIDTH = 720
# 50 fps, the fastest a GIF plays everywhere: its frame delay is in hundredths of a second, and browsers clamp a
# delay of 0 or 1 cs to 10 cs, so 2 cs is the floor (Leo, 2026-12-14: "id like to have 120hz vids/gifs"; the MP4
# carries the 120 fps). A GIF over the bound is made narrower first and slower only last (GIF_STEPS).
GIF_FPS = 50
GIF_STEPS = ((GIF_FPS, GIF_WIDTH), (GIF_FPS, 560), (GIF_FPS, 440), (25, 440), (25, 320), (10, 320))


class FlowError(ValueError):
    """A flow manifest that is not one."""


def problems(manifest: object) -> list[str]:
    """What is wrong with MANIFEST (a parsed flow file), empty when it is a flow."""
    if not isinstance(manifest, dict):
        return ["a flow is a JSON object"]
    out = [f"unknown key {key!r}" for key in sorted(set(manifest) - KEYS)]
    name = manifest.get("name")
    if not isinstance(name, str) or not NAME.fullmatch(name):
        out.append("name is lowercase words and dashes")
    if not isinstance(manifest.get("why"), str) or not manifest["why"].strip():
        out.append("why says what the flow shows and which change picks it")
    paths = manifest.get("paths")
    if not isinstance(paths, list) or not paths or not all(isinstance(p, str) and p and not p.startswith("/")
                                                           for p in paths):
        out.append("paths is a non-empty list of relative globs")
    steps = manifest.get("steps")
    if not isinstance(steps, list) or not steps:
        out.append("steps is a non-empty list")
    elif not any(isinstance(s, dict) and "shot" in s for s in steps):
        out.append("steps take at least one shot")
    if isinstance(steps, list):
        out += click_problems(steps)
    cleanup = manifest.get("cleanup", [])
    if not isinstance(cleanup, list) or not all(isinstance(s, dict) for s in cleanup):
        out.append("cleanup is a list of steps")
    if manifest.get("engine", "webkit") not in ENGINES:
        out.append(f"engine is one of {', '.join(ENGINES)}")
    fake = manifest.get("fakeHarness")
    if fake is not None and fake is not True and not (isinstance(fake, dict) and isinstance(fake.get("id"), str)
                                                      and fake["id"]):
        out.append('fakeHarness is true or {"id": HARNESS, "name"?: NAME}')
    every = (steps if isinstance(steps, list) else []) + (cleanup if isinstance(cleanup, list) else [])
    if fake is None and any(isinstance(s, dict) and "chat" in s for s in every):
        out.append("a chat step runs on the fake harness: a look host signs in to no model (name fakeHarness)")
    return out


def click_problems(steps: list) -> list[str]:
    """A click step's "ok" says the click was sent, not that it landed (docs/handbook in cmuxterm-hq:
    click-sent-is-not-click-landed.md). cmux#77990's composer look clicked the chip's Remove, every step said ok, and
    its composer-removed shot still showed the picture; the base copy's first read of the window had 45 nodes, none
    of the page's, and failed. So in a flow a click on an element first waits for that element with a `look` step,
    and every click is read back by a `look` step before the flow's next shot (or its end).

    A look counts every match, so it takes no "nth" (the capture kit, cmuxterm-hq build-fleet/pr_capture/
    nightly_steps.py check_look, refuses one): the look before a click with "nth" N waits for the click's element
    without the nth (the page has the element), and the click then picks the Nth match. cmux#83647's look planned
    with the annotation flow's nth on both and the kit refused it at capture, 25 minutes into the step."""
    out = []
    for index, step in enumerate(steps):
        look = step.get("look") if isinstance(step, dict) else None
        if isinstance(look, dict) and isinstance(look.get("element"), dict) and "nth" in look["element"]:
            out.append(f"step {index}: a look counts every match; its element takes no nth")
        click = step.get("click") if isinstance(step, dict) else None
        if not isinstance(click, dict):
            continue
        element = click.get("element")
        if isinstance(element, dict):
            element = {key: value for key, value in element.items() if key != "nth"}
            waited = next((s for s in reversed(steps[:index]) if isinstance(s, dict) and ("look" in s or "click" in s)),
                          None)
            look = waited.get("look") if waited else None
            if not (isinstance(look, dict) and look.get("element") == element and not look.get("absent")):
                out.append(f"step {index}: a click on an element waits for it with a look step just before it")
        later = [s for s in steps[index + 1:] if isinstance(s, dict)]
        until = next((i for i, s in enumerate(later) if "shot" in s or "click" in s), len(later))
        if not any("look" in s for s in later[:until]):
            out.append(f"step {index}: a click is read back by a look step before the next shot")
    return out


def load_flows(directory: Path = FLOW_DIR) -> list[dict]:
    """Every flow in DIRECTORY, by name; a file that is not a flow raises FlowError naming it (a broken flow must
    not quietly turn into the generic walk)."""
    flows = []
    for path in sorted(directory.glob("*.json")) if directory.is_dir() else []:
        try:
            manifest = json.loads(path.read_text())
        except (OSError, ValueError) as error:
            raise FlowError(f"{path.name}: {error}") from error
        bad = problems(manifest)
        if bad:
            raise FlowError(f"{path.name}: {'; '.join(bad)}")
        if manifest["name"] != path.stem:
            raise FlowError(f"{path.name}: name {manifest['name']!r} is not the file's name")
        flows.append(manifest)
    return flows


def glob_re(pattern: str) -> re.Pattern:
    out, index = "", 0
    while index < len(pattern):
        if pattern.startswith("**/", index):
            out, index = out + "(?:.*/)?", index + 3
        elif pattern.startswith("**", index):
            out, index = out + ".*", index + 2
        elif pattern[index] == "*":
            out, index = out + "[^/]*", index + 1
        elif pattern[index] == "?":
            out, index = out + "[^/]", index + 1
        else:
            out, index = out + re.escape(pattern[index]), index + 1
    return re.compile(out)


def matched(flow: dict, changed: list[str]) -> list[str]:
    """The paths of CHANGED the flow's globs match, in order."""
    globs = [glob_re(p) for p in flow["paths"]]
    return [path for path in changed if any(g.fullmatch(path) for g in globs)]


def glob_specificity(pattern: str) -> tuple[int, int]:
    """Specificity of a flow path glob: exact path (3) > single-folder glob (2) > recursive glob (1),
    then count of literal path segments so deeper prefixes beat shallower catch-alls."""
    if "**" in pattern:
        tier = 1
    elif "*" in pattern or "?" in pattern:
        tier = 2
    else:
        tier = 3
    literal_segments = sum(1 for seg in pattern.split("/") if seg and "*" not in seg and "?" not in seg)
    return (tier, literal_segments)


def match_score(flow: dict, changed: list[str]) -> tuple[int, int, int]:
    """Ranking score for FLOW on CHANGED: (matched_count, specificity_tier_sum, literal_depth_sum)."""
    compiled = [(glob_re(p), glob_specificity(p)) for p in flow["paths"]]
    count, tiers, depths = 0, 0, 0
    for path in changed:
        best_spec = None
        for regex, spec in compiled:
            if regex.fullmatch(path) and (best_spec is None or spec > best_spec):
                best_spec = spec
        if best_spec is not None:
            count += 1
            tiers += best_spec[0]
            depths += best_spec[1]
    return (count, tiers, depths)


def select(flows: list[dict], changed: list[str]) -> tuple[dict | None, list[str]]:
    """(the flow the change picks, its matching paths), or (None, []): the flow with the most matching paths,
    breaking ties by glob specificity (exact path > `*` > `**`, then deeper prefix), then first name."""
    best, best_paths, best_score = None, [], (0, 0, 0)
    for flow in flows:
        paths = matched(flow, changed)
        if not paths:
            continue
        score = match_score(flow, changed)
        if score > best_score:
            best, best_paths, best_score = flow, paths, score
    return best, best_paths


def materialize(value, fixture: Path):
    """VALUE (a flow's steps) with FIXTURE_TOKEN replaced by FIXTURE's path, in every string."""
    if isinstance(value, str):
        return value.replace(FIXTURE_TOKEN, str(fixture))
    if isinstance(value, list):
        return [materialize(v, fixture) for v in value]
    if isinstance(value, dict):
        return {k: materialize(v, fixture) for k, v in value.items()}
    return value


def fixture_png(dest: Path, width: int = 320, height: int = 200) -> Path:
    """A deterministic PNG at DEST: a plain gradient, so the chip has something to show and no one's file is read."""
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            rows += bytes((40 + 180 * x // width, 90 + 120 * y // height, 200 - 120 * x // width))

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b""))
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    return dest


def make_gif(mp4: Path, gif: Path, ffmpeg: str | None = None) -> str | None:
    """GIF from MP4 (ffmpeg palettegen/paletteuse, GIF_FPS, GIF_WIDTH wide, looping), under GIF_MAX_BYTES (narrower and
    slower until it fits). None when GIF was written; else why not."""
    ffmpeg = ffmpeg or shutil.which("ffmpeg")
    if not ffmpeg:
        return "no ffmpeg here to make a GIF"
    why = "no GIF made"
    for fps, width in GIF_STEPS:
        # Subsample the palettegen branch to <=10 fps (UI flow colors do not change on 20 ms intervals) and
        # crop GIF frames to dirty rectangles (diff_mode=rectangle): ~1.5-1.7x faster and smaller GIFs at full fps.
        palette_fps = min(10, fps)
        palette_prefix = f"fps={palette_fps}," if palette_fps < fps else ""
        filters = (f"fps={fps},scale={width}:-2:flags=lanczos,split[a][b];"
                   f"[a]{palette_prefix}palettegen=stats_mode=diff[p];"
                   "[b][p]paletteuse=dither=bayer:bayer_scale=4:diff_mode=rectangle")
        try:
            done = subprocess.run([ffmpeg, "-y", "-v", "error", "-i", str(mp4), "-filter_complex", filters,
                                   "-loop", "0", str(gif)], capture_output=True, text=True, timeout=300)
        except (OSError, subprocess.SubprocessError) as error:
            return f"ffmpeg: {error}"
        if done.returncode != 0 or not gif.is_file() or gif.stat().st_size == 0:
            why = (done.stderr or done.stdout or f"ffmpeg exited {done.returncode}").strip()[-200:]
            continue
        if gif.stat().st_size <= GIF_MAX_BYTES:
            return None
        why = f"the GIF was {gif.stat().st_size >> 10} KiB at {width} px, over {GIF_MAX_BYTES >> 10}"
    gif.unlink(missing_ok=True)
    return why
