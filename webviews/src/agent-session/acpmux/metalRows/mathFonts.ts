// KaTeX's fonts, for the app's Metal transcript: it draws an equation's glyphs with the page's own font files.
import { base64 } from "../composer/imageWork";

/** At the size a font is loaded and measured by. */
const PROBE = 1000;

type Face = { src: string; base: string };

export class MathFonts {
  private faces: Map<string, Face> | undefined;
  /** The files read so far, their fonts loaded: base64. */
  private readonly files = new Map<string, string>();
  private readonly ascents = new Map<string, number>();
  private pen: CanvasRenderingContext2D | null | undefined;

  /** The font text in `style` is drawn with: "KaTeX_Main", "KaTeX_Main bold", "KaTeX_Math italic". */
  nameOf({ fontFamily, fontWeight, fontStyle }: CSSStyleDeclaration): string {
    const faces = (this.faces ??= facesOfPage());
    const family = familyOf(fontFamily);
    const name = nameOf(family, fontWeight, fontStyle);
    return [name, family].find((one) => faces.has(one)) ?? "KaTeX_Main";
  }

  /** Its file, once `load` has read it. */
  file(name: string): string | undefined {
    return this.files.get(name);
  }

  /** Some were loaded: without, no equation can be read. */
  get any(): boolean {
    return this.files.size > 0;
  }

  /** Loads the fonts `names`; `file` has nothing of one that cannot be. */
  async load(names: Iterable<string>): Promise<void> {
    await Promise.allSettled(
      [...names].map(async (name) => {
        const face = this.faces?.get(name);
        if (!face) return;
        const [file] = await Promise.all([fileOf(face), document.fonts.load(cssOf(name))]);
        this.files.set(name, file);
      }),
    );
  }

  /** From the top of a line of its text to the baseline, to its size: of a font that is loaded. */
  ascent(name: string): number {
    let ascent = this.ascents.get(name);
    if (ascent === undefined) {
      ascent = (this.measure(name, "x")?.fontBoundingBoxAscent ?? 0) / PROBE;
      this.ascents.set(name, ascent);
    }
    return ascent;
  }

  /** How wide `text` is, to its size. */
  width(name: string, text: string): number {
    return (this.measure(name, text)?.width ?? 0) / PROBE;
  }

  private measure(name: string, text: string): TextMetrics | undefined {
    this.pen ??= document.createElement("canvas").getContext("2d");
    if (!this.pen) return undefined;
    this.pen.font = cssOf(name);
    return this.pen.measureText(text);
  }
}

const familyOf = (list: string) => list.split(",")[0]!.replace(/["']/g, "").trim();

function nameOf(family: string, weight: string, style: string): string {
  const bold = weight === "bold" || Number(weight) >= 600;
  return [family, bold && "bold", style === "italic" && "italic"].filter(Boolean).join(" ");
}

/** A name as the `font` shorthand has it. */
function cssOf(name: string): string {
  const [family, ...looks] = name.split(" ");
  return `${[...looks.reverse(), `${PROBE}px`].join(" ")} ${family}`;
}

/** KaTeX's faces by name, from the stylesheet that came with it. */
function facesOfPage(): Map<string, Face> {
  const faces = new Map<string, Face>();
  for (const sheet of document.styleSheets)
    for (const rule of rulesOf(sheet)) {
      if (!(rule instanceof CSSFontFaceRule)) continue;
      const read = (property: string) => rule.style.getPropertyValue(property);
      const family = familyOf(read("font-family"));
      const src = /url\(["']?([^"')]+)/.exec(read("src"))?.[1];
      if (!src || !family.startsWith("KaTeX_")) continue;
      faces.set(nameOf(family, read("font-weight"), read("font-style")), {
        src,
        base: sheet.href ?? document.baseURI,
      });
    }
  return faces;
}

function rulesOf(sheet: CSSStyleSheet): Iterable<CSSRule> {
  try {
    return sheet.cssRules;
  } catch {
    // Another origin's: none of KaTeX's.
    return [];
  }
}

/** A face's file; the bundle has it in the stylesheet itself (scripts/agent-pane/katexStylePlugin.mjs). */
async function fileOf({ src, base }: Face): Promise<string> {
  if (src.startsWith("data:")) return src.slice(src.indexOf(",") + 1);
  const answer = await fetch(new URL(src, base));
  return base64(new Uint8Array(await answer.arrayBuffer()));
}
