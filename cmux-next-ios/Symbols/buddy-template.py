# Buddy (the block cursor with two eyes cut out) as an SF Symbols v3 static template, Regular-M only.
import sys
S = 74 / 15                        # 24-grid units -> template points (glyph 74 pt tall, cap height 70.46)
X0, Y0 = 1330.0, 1053.77 - 0.0     # template position of grid (5, 4.5)
def P(x, y): return f"{X0 + (x - 5) * S:.3f} {Y0 + (y - 4.5) * S:.3f}"
K = 0.5523
def rrect(x0, y0, x1, y1, r, cw=True):
    # rounded rect; cw = clockwise on screen
    pts = []
    if cw:
        pts.append(f"M {P(x0 + r, y0)}"); pts.append(f"L {P(x1 - r, y0)}")
        pts.append(f"C {P(x1 - r + r*K, y0)} {P(x1, y0 + r - r*K)} {P(x1, y0 + r)}"); pts.append(f"L {P(x1, y1 - r)}")
        pts.append(f"C {P(x1, y1 - r + r*K)} {P(x1 - r + r*K, y1)} {P(x1 - r, y1)}"); pts.append(f"L {P(x0 + r, y1)}")
        pts.append(f"C {P(x0 + r - r*K, y1)} {P(x0, y1 - r + r*K)} {P(x0, y1 - r)}"); pts.append(f"L {P(x0, y0 + r)}")
        pts.append(f"C {P(x0, y0 + r - r*K)} {P(x0 + r - r*K, y0)} {P(x0 + r, y0)} Z")
    else:
        pts.append(f"M {P(x0 + r, y0)}")
        pts.append(f"C {P(x0 + r - r*K, y0)} {P(x0, y0 + r - r*K)} {P(x0, y0 + r)}"); pts.append(f"L {P(x0, y1 - r)}")
        pts.append(f"C {P(x0, y1 - r + r*K)} {P(x0 + r - r*K, y1)} {P(x0 + r, y1)}"); pts.append(f"L {P(x1 - r, y1)}")
        pts.append(f"C {P(x1 - r + r*K, y1)} {P(x1, y1 - r + r*K)} {P(x1, y1 - r)}"); pts.append(f"L {P(x1, y0 + r)}")
        pts.append(f"C {P(x1, y0 + r - r*K)} {P(x1 - r + r*K, y0)} {P(x1 - r, y0)}"); pts.append(f"L {P(x0 + r, y0)} Z")
    return " ".join(pts)
d = " ".join([rrect(5, 4.5, 19, 19.5, 4, True), rrect(8.3, 9, 10.7, 13.6, 1.2, False), rrect(13.3, 9, 15.7, 13.6, 1.2, False)])
left, right = X0 - 6, X0 + 14 * S + 6
line = 'style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;"'
svg = f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<!--cmux buddy: the terminal's block cursor with two eyes cut out (cmux-next iOS, 2026-12-15)-->
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
 <!--glyph: "cmux.buddy"-->
 <g id="Notes">
  <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
  <text style="stroke:none;fill:black;font-family:sans-serif;font-size:13;font-weight:bold;" transform="matrix(1 0 0 1 263 322)">Weight/Scale Variations</text>
  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>
 </g>
 <g id="Guides">
  <line id="Baseline-S" {line} x1="263" x2="3036" y1="696" y2="696"/>
  <line id="Capline-S" {line} x1="263" x2="3036" y1="625.541" y2="625.541"/>
  <line id="Baseline-M" {line} x1="263" x2="3036" y1="1126" y2="1126"/>
  <line id="Capline-M" {line} x1="263" x2="3036" y1="1055.54" y2="1055.54"/>
  <line id="Baseline-L" {line} x1="263" x2="3036" y1="1556" y2="1556"/>
  <line id="Capline-L" {line} x1="263" x2="3036" y1="1485.54" y2="1485.54"/>
  <line id="left-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{left:.3f}" x2="{left:.3f}" y1="1030.79" y2="1150.12"/>
  <line id="right-margin-Regular-M" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="{right:.3f}" x2="{right:.3f}" y1="1030.79" y2="1150.12"/>
 </g>
 <g id="Symbols">
  <g id="Regular-M">
   <path d="{d}"/>
  </g>
 </g>
</svg>
'''
open(sys.argv[1], "w").write(svg)
# preview: just the glyph
open(sys.argv[2], "w").write(f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="{left-10:.1f} 1040 {right-left+20:.1f} 100" width="400" height="{400*100/(right-left+20):.0f}"><rect x="0" y="0" width="5000" height="5000" fill="white"/><line x1="0" x2="5000" y1="1126" y2="1126" stroke="#27AAE1" stroke-width="0.4"/><line x1="0" x2="5000" y1="1055.54" y2="1055.54" stroke="#27AAE1" stroke-width="0.4"/><path d="{d}" fill="black"/></svg>')
