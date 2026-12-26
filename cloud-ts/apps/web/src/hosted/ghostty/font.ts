// The fonts of this device, for Ghostty's font stack. A page cannot read the files of a system font,
// so the browser measures and draws its glyphs, and Ghostty does the rest. The other side is
// src/font/face/web.zig in ghostty-renderer/ghostty.patch.

const BOLD = 1;
const ITALIC = 2;
const EMOJI = 4;
const FALLBACK = 8;

/** A font whose glyph for every character is blank and seven ems wide. Behind a font in a font list,
 * it shows which characters that font does not have. */
const BLANK = "cmux blank";
const BLANK_WIDTH = 7;
const BLANK_FILE =
  "AAEAAAAKAIAAAwAgT1MvMoV4iJcAAACsAAAAYGNtYXAAIQB3AAABDAAAADBnbHlmLBXuGgAAATwAAABAaGVhZF8oQPAAAAF8AAAANmhoZWEDLBqTAAABtAAAACRobXR4NrAAAAAAAdgAAAAIbG9jYQAAAGAAAAHgAAAADG1heHAABAAFAAAB7AAAACBuYW1lB9kXtwAAAgwAAAB+cG9zdAADAAAAAAKMAAAAIAAEG1gBkAAFAAACigJYAAAASwKKAlgAAAFeADIBLAAAAAAAAAAAAAAAAP////////////////////9jbXV4AEAAIP//AyD/OAAAAyAAyAAAAAEAAAAAAfQCvAAAACAAAAAAAAIAAAAGAAAAFAADAAoAAAAUAA0AAAAAABwAAAAAAAAAAQAAACAAEP//AAAAAQABAAAAAAAKAAoAAgAAAQEBAAAACv/2AAAAAAAKAAAAAAEAAAAAAAoACgACAAABAQEAAAAK//YAAAAAAAoAAAAAAQAAAAEAAABwxUFfDzz1AAsD6AAAAAAAAAAAAAAAAAAAAAAAAAAAAAoACgAAAAgAAgABAAAAAAABAAADIP84AAAbWAAAAAAACgABAAAAAAAAAAAAAAAAAAAAAhtYAAAbWAAAAAAAAAAAACAAAABAAAEAAAACAAMAAQAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAEADYAAwABBAkAAQAUAAAAAwABBAkAAgAOABQAAwABBAkABAAUACIAAwABBAkABgASADYAYwBtAHUAeAAgAGIAbABhAG4AawBSAGUAZwB1AGwAYQByAGMAbQB1AHgAIABiAGwAYQBuAGsAYwBtAHUAeABiAGwAYQBuAGsAAAADAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";

const GENERIC = /^(?:serif|sans-serif|monospace|system-ui|ui-[a-z-]+)$/;
/** Emoji by default, and the parts of longer ones. */
const EMOJI_DEFAULT = /^\p{Emoji_Presentation}/u;
const EMOJI_PART = /^(?:\p{Emoji}|\p{Emoji_Component})/u;
const MEASURE = 1000;

let context: CanvasRenderingContext2D | null = null;
let blank = false;

/** Loads the probe font. Without it, a named font is taken to have only the simple scripts. */
export async function loadFonts(): Promise<void> {
  if (context) return;
  const canvas = document.createElement("canvas");
  context = canvas.getContext("2d", { willReadFrequently: true });
  if (!context) throw new Error("no 2D canvas");
  context.textBaseline = "alphabetic";
  try {
    const file = Uint8Array.from(atob(BLANK_FILE), (character) => character.charCodeAt(0));
    (document.fonts as FontFaceSet & { add(font: FontFace): void }).add(await new FontFace(BLANK, file.buffer).load());
    context.font = `100px "${BLANK}"`;
    blank = Math.round(context.measureText("A水").width) === 2 * BLANK_WIDTH * 100;
  } catch {
    blank = false;
  }
}

function quoted(family: string): string {
  return GENERIC.test(family) ? family : `"${family.replaceAll(/["\\]/g, "")}"`;
}

function css(family: string, style: number, size: number): string {
  const slant = style & ITALIC ? "italic " : "";
  const weight = style & BOLD ? "bold " : "";
  return `${slant}${weight}${size}px ${family}`;
}

/** Text with the variation selectors that Ghostty takes out, so the browser picks the right font. */
export function presented(text: string, style: number): string {
  const characters = [...text];
  if (!(style & EMOJI)) return /^\p{Extended_Pictographic}$/u.test(text) ? `${text}\ufe0e` : text;
  return characters
    .map((character, index) => {
      const next = characters[index + 1] ?? "";
      const plain = /^\p{Emoji}$/u.test(character) && !/^\p{Emoji_Presentation}$/u.test(character);
      return plain && !/^\p{Emoji_Modifier}/u.test(next) ? `${character}\ufe0f` : character;
    })
    .join("");
}

export function fontImports(memory: () => ArrayBuffer) {
  if (!context) throw new Error("loadFonts first");
  const paint = context;
  const decoder = new TextDecoder();
  const read = (pointer: number, length: number) => decoder.decode(new Uint8Array(memory(), pointer, length));
  const width = (font: string, text: string) => {
    paint.font = font;
    return paint.measureText(text).width;
  };

  const hasFamily = (family: string) => {
    if (GENERIC.test(family)) return true;
    const sample = "mmMMwwWWllii10";
    return ["serif", "monospace"].some(
      (other) => width(`100px ${quoted(family)}, ${other}`, sample) !== width(`100px ${other}`, sample),
    );
  };
  const hasText = (family: string, style: number, text: string) => {
    if (style & EMOJI) return EMOJI_PART.test(text);
    if (style & FALLBACK) return true;
    if (text >= " " && text <= "~") return true;
    if (EMOJI_DEFAULT.test(text)) return false;
    if (GENERIC.test(family) || !blank) return (text.codePointAt(0) ?? 0) < 0x2e80;
    return width(css(`${quoted(family)}, "${BLANK}"`, style, 100), text) < (BLANK_WIDTH - 1) * 100;
  };

  return {
    hasFamily: (family: number, length: number) => (hasFamily(read(family, length)) ? 1 : 0),
    hasText: (family: number, familyLength: number, style: number, text: number, textLength: number) =>
      hasText(read(family, familyLength), style, read(text, textLength)) ? 1 : 0,
    metrics(family: number, length: number, style: number, out: number) {
      const name = read(family, length);
      paint.font = css(quoted(name), style, MEASURE);
      let cell = 0;
      let above = 0;
      let below = 0;
      for (let code = 0x20; code < 0x7f; code++) {
        const box = paint.measureText(String.fromCharCode(code));
        cell = Math.max(cell, box.width);
        above = Math.max(above, box.actualBoundingBoxAscent);
        below = Math.max(below, box.actualBoundingBoxDescent);
      }
      const line = paint.measureText("M");
      const values = [
        cell,
        line.fontBoundingBoxAscent,
        -line.fontBoundingBoxDescent,
        paint.measureText("H").actualBoundingBoxAscent,
        paint.measureText("x").actualBoundingBoxAscent,
        above + below,
      ].map((value) => value / MEASURE);
      const wide = hasText(name, style, "水");
      paint.font = css(quoted(name), style, MEASURE);
      values.push(wide ? paint.measureText("水").width / MEASURE : -1);
      new Float64Array(memory(), out, values.length).set(values);
    },
    measure(
      family: number,
      familyLength: number,
      style: number,
      size: number,
      text: number,
      textLength: number,
      out: number,
    ) {
      paint.font = css(quoted(read(family, familyLength)), style, size);
      const box = paint.measureText(presented(read(text, textLength), style));
      new Float64Array(memory(), out, 4).set([
        -box.actualBoundingBoxLeft,
        -box.actualBoundingBoxDescent,
        box.actualBoundingBoxLeft + box.actualBoundingBoxRight,
        box.actualBoundingBoxAscent + box.actualBoundingBoxDescent,
      ]);
    },
    rasterize(
      family: number,
      familyLength: number,
      style: number,
      size: number,
      text: number,
      textLength: number,
      x: number,
      y: number,
      scaleX: number,
      scaleY: number,
      wide: number,
      high: number,
      out: number,
    ) {
      const { canvas } = paint;
      if (canvas.width < wide || canvas.height < high) {
        // This also resets the context, so all of its state is set below.
        canvas.width = Math.max(canvas.width, wide);
        canvas.height = Math.max(canvas.height, high);
      }
      paint.setTransform(1, 0, 0, 1, 0, 0);
      paint.clearRect(0, 0, wide, high);
      paint.textBaseline = "alphabetic";
      paint.fillStyle = "#fff";
      paint.font = css(quoted(read(family, familyLength)), style, size);
      paint.setTransform(scaleX, 0, 0, scaleY, x, high - y);
      paint.fillText(presented(read(text, textLength), style), 0, 0);
      paint.setTransform(1, 0, 0, 1, 0, 0);

      const { data } = paint.getImageData(0, 0, wide, high);
      const pixels = new Uint8Array(memory(), out, wide * high * (style & EMOJI ? 4 : 1));
      if (style & EMOJI)
        for (let at = 0; at < data.length; at += 4) {
          const alpha = data[at + 3]!;
          pixels[at] = (data[at + 2]! * alpha + 127) / 255;
          pixels[at + 1] = (data[at + 1]! * alpha + 127) / 255;
          pixels[at + 2] = (data[at]! * alpha + 127) / 255;
          pixels[at + 3] = alpha;
        }
      else for (let at = 0; at < pixels.length; at++) pixels[at] = data[at * 4 + 3]!;
    },
  };
}
