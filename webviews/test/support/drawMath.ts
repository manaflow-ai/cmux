// An equation's layout (src/agent-session/acpmux/metalRows/schema.ts `MetalMathLayout`) drawn as the app draws it, on a
// canvas, in the fonts it was sent.
import type { MetalMath, MetalMathInk } from "../../src/agent-session/acpmux/metalRows/schema";

/** The family a sent font draws under. */
export const appFont = (name: string) => `app-${name.replaceAll(" ", "-")}`;

/** `math` in text of `size` px, its baseline where a line of a column of `width` px has it. One wider than its column starts
 * at the column's left. */
export function drawMath(math: MetalMath, size: number, width: number): HTMLCanvasElement {
  const { w = 0, up = 0, down = 0, ink = [], tag, block } = math;
  const canvas = document.createElement("canvas");
  const scale = size / 1000;
  const top = Math.ceil(up * scale);
  Object.assign(canvas, { width: Math.ceil(Math.max(width, w * scale)), height: top + Math.ceil(down * scale) });
  canvas.style.cssText = `display:block;position:absolute;left:0;top:${up * scale - top}px`;
  const pen = canvas.getContext("2d")!;
  const put = (part: readonly MetalMathInk[], left: number) => {
    pen.setTransform(scale, 0, 0, scale, left, top);
    for (const one of part) drawInk(pen, one, math.fonts!);
  };
  put(ink, block ? Math.max(0, (width - w * scale) / 2) : 0);
  if (tag) put(tag.ink, width - tag.w * scale);
  return canvas;
}

function drawInk(
  pen: CanvasRenderingContext2D,
  { c = "black", r = [], p = [], g = [] }: MetalMathInk,
  fonts: string[],
) {
  pen.fillStyle = c;
  // The page draws a box and its borders as whole pixels, a border one at least and no part of another.
  const { a: scale, e: left, f: top } = pen.getTransform();
  pen.save();
  pen.resetTransform();
  for (const [x, y, w, h, how] of r) {
    const side = (from: number, size: number, long: boolean) => {
      const ends = [Math.round(from), Math.round(from + size * scale)] as const;
      const thick = Math.max(1, long ? ends[1] - ends[0] : Math.floor(size * scale));
      return [!long && how === 2 ? ends[1] - thick : ends[0], thick] as const;
    };
    const [across, wide] = side(left + x * scale, w, w >= h);
    const [down, tall] = side(top + y * scale, h, h >= w);
    pen.fillRect(across, down, wide, tall);
  }
  pen.restore();
  for (const [x, y, w, h, sx, sy, dx, dy, d] of p) {
    pen.save();
    pen.beginPath();
    pen.rect(x, y, w, h);
    pen.clip();
    pen.transform(sx, 0, 0, sy, dx, dy);
    pen.fill(new Path2D(d));
    pen.restore();
  }
  for (const [font, size, y, text, ...xs] of g) {
    pen.font = `${size}px ${appFont(fonts[font]!)}`;
    Array.from(text).forEach((char, at) => pen.fillText(char, xs[at]!, y));
  }
}
