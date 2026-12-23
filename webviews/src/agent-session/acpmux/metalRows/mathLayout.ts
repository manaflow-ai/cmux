// An equation's drawing, for the app's Metal transcript: KaTeX's own layout, read off a copy nobody sees. The copy is set at
// 1,000 px, so that what is read is in thousandths of a text's size and serves every size. The app knows no TeX: it draws
// the glyphs, the rules and the paths where this says.
import type { MathFonts } from "./mathFonts";
import type { MetalMathInk, MetalMathLayout } from "./schema";

const EM = 1000;
/** The text's colour in the copy: another one is a colour the equation names. */
const TEXT = "rgb(1, 2, 3)"; // colour-allow: a mark on a hidden copy, never drawn
/** Past it an equation stays its source. */
const MOST_GLYPHS = 2_000;
/** Nodes read between two looks at the clock. */
const AT_ONCE = 16;

/** The boxes katex.css or KaTeX itself gives a border or a fill. */
const DRAWN =
  ".frac-line, .overline-line, .underline-line, .hline, .hdashline, .vertical-separator, .rule, .fbox, .fcolorbox, .colorbox, .sout, .angl";
/** Text with nothing to draw in it. */
const BLANK = /^[\s\u00a0\u200b]*$/;

export type Read = MetalMathLayout | "too long" | { missing: ReadonlySet<string> };

/** Reads what KaTeX's `html` draws, a few nodes at a time. `missing`: fonts of it that `fonts` has not loaded, without which no
 * place is right. */
export function* readEquation(html: string, fonts: MathFonts): Generator<undefined, Read> {
  const parsed = new DOMParser().parseFromString(html, "text/html").body;
  // What VoiceOver reads on the page.
  parsed.querySelector(".katex-mathml")?.remove();
  if (parsed.textContent.length > MOST_GLYPHS) return "too long";
  const frame = document.createElement("div");
  frame.ariaHidden = "true";
  frame.style.cssText = "position:fixed;top:0;left:0;width:0;height:0;overflow:hidden;contain:strict;visibility:hidden";
  const line = document.createElement("div");
  // A line of no height of its own, so that it is as tall as the equation makes a line of text.
  line.style.cssText = `position:absolute;width:max-content;white-space:nowrap;font:${EM}px/0 serif;letter-spacing:0;word-spacing:0;text-align:left;color:${TEXT}`;
  line.append(...parsed.childNodes);
  const root = line.querySelector<HTMLElement>(".katex-html");
  if (!root) return "too long";
  line.querySelector<HTMLElement>(".katex-display")?.style.setProperty("margin", "0");
  // Its foot is on the baseline of the first line.
  const foot = document.createElement("span");
  foot.style.cssText = "display:inline-block;width:0;height:0";
  const tag = root.querySelector(":scope > .tag");
  tag?.remove();
  // Laid out a part at a time, for a long one is not one long task. A later line's own parts move it, so lines stay whole.
  const parts = root.querySelector(":scope > .newline")
    ? [[...root.childNodes]]
    : [...root.childNodes].map((one) => [one]);
  root.replaceChildren(foot);
  frame.append(line);
  document.body.append(frame);
  try {
    const missing = new Set<string>();
    const names: string[] = [];
    const pen = new Pen(root, fonts, names, missing);
    for (const part of parts) {
      root.append(...part);
      // oxlint-disable-next-line cmux-perf/layout-thrash-in-loop -- a layout for each part, in a task of its own, is the point
      pen.from(line.getBoundingClientRect().left, foot.getBoundingClientRect().bottom);
      for (const node of part) yield* pen.draw(node);
    }
    const { ink } = pen;
    const box = line.getBoundingClientRect();
    const baseline = foot.getBoundingClientRect().bottom;
    if (tag) root.append(tag);
    const side = tag?.getBoundingClientRect();
    const aside = new Pen(root, fonts, names, missing);
    aside.from(side?.left ?? 0, baseline);
    if (tag) yield* aside.draw(tag);
    const tagged = aside.ink;
    if (missing.size) return { missing };
    return {
      w: Math.round(box.width),
      up: Math.round(baseline - box.top),
      down: Math.round(box.bottom - baseline),
      fonts: names,
      ink,
      ...(tagged.length && { tag: { w: Math.round(side!.width), ink: tagged } }),
    };
  } finally {
    frame.remove();
  }
}

/** Reads what the nodes under `root` draw. */
class Pen {
  readonly ink: MetalMathInk[] = [];
  private readonly range = document.createRange();
  private left = 0;
  private baseline = 0;
  /** Equations numbered so far. */
  private numbered = 0;

  constructor(
    private readonly root: Element,
    private readonly fonts: MathFonts,
    private readonly names: string[],
    private readonly missing: Set<string>,
  ) {}

  /** Where the left edge and the baseline are now. */
  from(left: number, baseline: number): void {
    this.left = left;
    this.baseline = baseline;
  }

  *draw(part: Node): Generator<undefined, void> {
    const nodes = document.createTreeWalker(part, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    let count = 0;
    for (let node: Node | null = part; node; node = nodes.nextNode()) {
      if (node instanceof Text) this.text(node);
      else if (node instanceof SVGPathElement) this.path(node);
      else if (node instanceof SVGLineElement) this.stroke(node);
      else if (node instanceof HTMLElement) this.box(node);
      if ((count += 1) % AT_ONCE === 0) yield;
    }
    yield;
  }

  /** Where what is drawn next in `color` goes; undefined when it is not seen. */
  private in(color: string): MetalMathInk | undefined {
    const [, red, green, blue, alpha] = /^rgba?\((\d+), (\d+), (\d+)(?:, ([\d.]+))?\)$/.exec(color) ?? [];
    if (red === undefined || alpha === "0") return undefined;
    const parts = [red, green, blue, ...(alpha === undefined ? [] : [Number(alpha) * 255])];
    const c =
      color === TEXT
        ? undefined
        : `#${parts.map((part) => Math.round(Number(part)).toString(16).padStart(2, "0")).join("")}`;
    let last = this.ink.at(-1);
    if (!last || last.c !== c) this.ink.push((last = c === undefined ? {} : { c }));
    return last;
  }

  private text(node: Text): void {
    if (BLANK.test(node.data)) return;
    const style = getComputedStyle(node.parentElement!);
    this.range.selectNodeContents(node);
    const { left, top } = this.range.getBoundingClientRect();
    const xs: number[] = [];
    let at = 0;
    for (const char of node.data) {
      this.range.setStart(node, at);
      this.range.setEnd(node, (at += char.length));
      xs.push(at === char.length ? left : this.range.getBoundingClientRect().left);
    }
    this.run(style, top, node.data, xs);
  }

  /** `text` in a line of text whose top is `top`, each of its characters at its place in `xs`. */
  private run(style: CSSStyleDeclaration, top: number, text: string, xs: readonly number[]): void {
    const { fonts, names } = this;
    const name = fonts.nameOf(style);
    // Another font stands in for it now, whose measures are not its own.
    if (fonts.file(name) === undefined) {
      this.missing.add(name);
      return;
    }
    const ink = this.in(style.color);
    if (!ink) return;
    let font = names.indexOf(name);
    if (font < 0) font = names.push(name) - 1;
    const size = parseFloat(style.fontSize);
    const y = top + fonts.ascent(name) * size - this.baseline;
    (ink.g ??= []).push([font, Math.round(size), Math.round(y), text, ...xs.map((x) => Math.round(x - this.left))]);
  }

  private box(node: HTMLElement): void {
    if (node.matches(".eqn-num")) return this.number(node);
    if (!node.matches(DRAWN)) return;
    const style = getComputedStyle(node);
    const { left, top, width, height } = node.getBoundingClientRect();
    const fill = (color: string, x: number, y: number, w: number, h: number, how?: 1 | 2) => {
      const ink = w > 0 && h > 0 ? this.in(color) : undefined;
      if (!ink) return;
      const box = [Math.round(x - this.left), Math.round(y - this.baseline), Math.round(w), Math.round(h)] as const;
      (ink.r ??= []).push(how ? [...box, how] : box);
    };
    fill(style.backgroundColor, left, top, width, height);
    // A rule is one border that fills it, beside another.
    if (node.matches(".rule")) return fill(style.borderTopColor, left, top, width, height);
    const side = (name: "Top" | "Right" | "Bottom" | "Left") => ({
      size: style[`border${name}Style`] === "none" ? 0 : parseFloat(style[`border${name}Width`]),
      color: style[`border${name}Color`],
      how: style[`border${name}Style`] === "dashed" ? (1 as const) : undefined,
    });
    const [over, right, under, before] = [side("Top"), side("Right"), side("Bottom"), side("Left")];
    fill(over.color, left, top, width, over.size, over.how);
    fill(under.color, left, top + height - under.size, width, under.size, under.how ?? 2);
    fill(before.color, left, top, before.size, height, before.how);
    fill(right.color, left + width - right.size, top, right.size, height, right.how ?? 2);
  }

  /** The number katex.css counts and writes before it. */
  private number(node: HTMLElement): void {
    const style = getComputedStyle(node);
    const name = this.fonts.nameOf(style);
    const { left, top } = node.getBoundingClientRect();
    const text = `(${(this.numbered += 1)})`;
    const size = parseFloat(style.fontSize);
    const xs = Array.from(text, (_, at) => left + size * this.fonts.width(name, text.slice(0, at)));
    this.run(style, top, text, xs);
  }

  /** What is seen of an svg: its own box, in those of the elements around it that hide what is out of them. */
  private seen(svg: Element): [x: number, y: number, w: number, h: number] {
    let { left, top, right, bottom } = svg.getBoundingClientRect();
    for (let at = svg.parentElement; at && at !== this.root; at = at.parentElement) {
      if (getComputedStyle(at).overflowX !== "hidden") continue;
      const box = at.getBoundingClientRect();
      [left, top] = [Math.max(left, box.left), Math.max(top, box.top)];
      [right, bottom] = [Math.min(right, box.right), Math.min(bottom, box.bottom)];
    }
    const [x, y, w, h] = [left - this.left, top - this.baseline, right - left, bottom - top].map(Math.round);
    return [x!, y!, w!, h!];
  }

  /** A root, a brace, an arrow or a tall bracket. */
  private path(node: SVGPathElement): void {
    const ink = this.in(getComputedStyle(node.ownerSVGElement!).color);
    const place = node.getScreenCTM();
    const d = node.getAttribute("d");
    if (!ink || !place || !d) return;
    const [x, y] = [place.e - this.left, place.f - this.baseline].map(Math.round);
    const [wide, tall] = [place.a, place.d].map((one) => Number(one.toFixed(4)));
    (ink.p ??= []).push([...this.seen(node.ownerSVGElement!), wide!, tall!, x!, y!, d]);
  }

  /** The stroke of a cancelled part, as the path of its outline. */
  private stroke(node: SVGLineElement): void {
    const ink = this.in(getComputedStyle(node.ownerSVGElement!).color);
    const place = node.getScreenCTM();
    if (!ink || !place) return;
    const at = (x: SVGAnimatedLength, y: SVGAnimatedLength) => [
      place.a * x.baseVal.value + place.e - this.left,
      place.d * y.baseVal.value + place.f - this.baseline,
    ];
    const [x1, y1] = at(node.x1, node.y1) as [number, number];
    const [x2, y2] = at(node.x2, node.y2) as [number, number];
    const half = parseFloat(getComputedStyle(node).strokeWidth) / 2 / Math.hypot(x2 - x1, y2 - y1);
    const [aside, down] = [(y1 - y2) * half, (x2 - x1) * half];
    const corners = [
      [x1 + aside, y1 + down],
      [x2 + aside, y2 + down],
      [x2 - aside, y2 - down],
      [x1 - aside, y1 - down],
    ];
    const d = `M${corners.map((corner) => corner.map(Math.round).join(" ")).join("L")}Z`;
    (ink.p ??= []).push([...this.seen(node.ownerSVGElement!), 1, 1, 0, 0, d]);
  }
}
