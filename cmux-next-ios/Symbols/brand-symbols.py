"""Writes the agent brand marks (Claude Code, Codex) as custom SF Symbols, from CmuxAgentBrands' paths.

    python3 cmux-next-ios/Symbols/brand-symbols.py

Each mark is fitted into a 78 pt square centered on the Regular-M cap height, like cmux.buddy, so a tab
draws its agent's mark at the size and in the tint it drew the SF Symbol. One color (a template): the
tabs tint their symbols.
"""
import pathlib, re

ROOT = pathlib.Path(__file__).resolve().parent
CATALOG = ROOT.parent.parent / "Packages/Shared/CmuxAgentBrands/Sources/CmuxAgentBrands/AgentBrandCatalog+Generated.swift"
MARKS = {"cmux.agent.claude": "claude", "cmux.agent.codex": "openai"}
SIDE, CENTER_Y, LEFT = 78.0, (1055.54 + 1126) / 2, 1330.0


def spec(brand):
    text = CATALOG.read_text()
    block = text[text.index(f"        .{brand}: AgentBrandSpec("):]
    box = re.search(r"viewBox: AgentBrandRect\(x: ([\d.]+), y: ([\d.]+), width: ([\d.]+), height: ([\d.]+)\)", block)
    d = re.search(r'AgentBrandPathSpec\(d: "([^"]+)"', block).group(1)
    return [float(v) for v in box.groups()], d


def transform(d, box):
    x0, y0, w, h = box
    scale = SIDE / max(w, h)
    top = CENTER_Y - h * scale / 2
    out, nums = [], []
    for token in re.findall(r"[MLCZ]|-?[\d.]+(?:e-?\d+)?", d):
        if token in "MLCZ":
            out.append(token)
            continue
        nums.append(float(token))
        if len(nums) == 2:
            x, y = nums
            out.append(f"{LEFT + (x - x0) * scale:.3f} {top + (y - y0) * scale:.3f}")
            nums = []
    assert not re.search(r"[a-z]", d), "relative commands are not handled"
    return " ".join(out), LEFT + w * scale


TEMPLATE = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<!--{name}: from CmuxAgentBrands by cmux-next-ios/Symbols/brand-symbols.py; do not edit-->
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
 <g id="Notes">
  <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
  <text style="stroke:none;fill:black;font-family:sans-serif;font-size:13;font-weight:bold;" transform="matrix(1 0 0 1 263 322)">Weight/Scale Variations</text>
  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>
 </g>
 <g id="Guides">
  <line id="Baseline-S" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="696" y2="696"/>
  <line id="Capline-S" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="625.541" y2="625.541"/>
  <line id="Baseline-M" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1126" y2="1126"/>
  <line id="Capline-M" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1055.54" y2="1055.54"/>
  <line id="Baseline-L" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1556" y2="1556"/>
  <line id="Capline-L" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1485.54" y2="1485.54"/>
  <line id="left-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{left:.3f}" x2="{left:.3f}" y1="1030.79" y2="1150.12"/>
  <line id="right-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{right:.3f}" x2="{right:.3f}" y1="1030.79" y2="1150.12"/>
 </g>
 <g id="Symbols">
  <g id="Regular-M">
   <path d="{d}"/>
  </g>
 </g>
</svg>
"""

for name, brand in MARKS.items():
    box, d = spec(brand)
    path, right = transform(d, box)
    folder = ROOT / "Symbols.xcassets" / f"{name}.symbolset"
    folder.mkdir(parents=True, exist_ok=True)
    (folder / f"{name}.svg").write_text(TEMPLATE.format(name=name, left=LEFT - 4, right=right + 4, d=path))
    (folder / "Contents.json").write_text(
        '{\n  "info" : {\n    "author" : "xcode",\n    "version" : 1\n  },\n  "symbols" : [\n    {\n'
        f'      "filename" : "{name}.svg",\n      "idiom" : "universal"\n    }}\n  ]\n}}\n')
    print(folder)
