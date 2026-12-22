# SPDX-License-Identifier: MIT
"""typesafe-computer-use's own perception (screenshot, Apple Vision OCR and accessibility, merged) as a small server for
ax_ocr.py. Its decisions need a paid key, so nothing here decides: the eval names the item to act on. Runs in a virtual
environment with that tool's package, version 0.2.0 at 57cdfc5f. One JSON line in, one out.

The tool takes its picture with `screencapture`, which a program started over ssh may not use; the picture of the window
comes from the caller and is put at the window's place on an empty screen."""

import json
import sys
import time

import Quartz
from PIL import Image
from typesafe_computer_use import macos, perception
from typesafe_computer_use.models import Screen

screen, items = None, []
for line in sys.stdin:
    q = json.loads(line)
    t = time.monotonic()
    try:
        if q["op"] == "look":
            shot = Image.open(q["shot"]).convert("RGB")
            x, y, w, h = q["window"]
            scale = shot.width / w
            size = Quartz.CGDisplayBounds(Quartz.CGMainDisplayID()).size
            image = Image.new("RGB", (round(size.width * scale), round(size.height * scale)), "white")
            image.paste(shot, (round(x * scale), round(y * scale)))
            screen = Screen(image=image, scale=scale, app=q["app"], field=None, url=None, pid=q["pid"], window=(x, y, w, h))
            timing: dict = {}
            items = perception.perceive(screen, 255, "(none)", timing)
            out = {"items": [{"i": i.index, "text": i.text, "role": i.role, "source": i.source, "at": screen.to_points(i),
                              "pressable": i.index in screen.ax_refs} for i in items],
                   "timing": {k: v for k, v in timing.items() if isinstance(v, (int, float))}}
        else:  # act the way its actions.py does: press the element behind the item, else click the item's middle
            item = next(i for i in items if i.index == q["i"])
            ref = screen.ax_refs.get(item.index)
            if ref is not None and macos.ax_press(ref):
                out = {"by": "press"}
            else:
                macos.click_at(screen.to_points(item))
                out = {"by": "click"}
    except Exception as e:
        out = {"error": f"{type(e).__name__}: {e}"}
    out["ms"] = round((time.monotonic() - t) * 1000, 1)
    print(json.dumps(out), flush=True)
