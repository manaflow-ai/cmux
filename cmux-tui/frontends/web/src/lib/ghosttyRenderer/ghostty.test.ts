// @ts-expect-error This package has no types of Node.
import { readFileSync } from "node:fs";
// @ts-expect-error This package has no types of Node.
import { gunzipSync } from "node:zlib";
import { beforeEach, describe, expect, it } from "vitest";
import { presented } from "./font";
import { colors, start, type GhosttyExports } from "./wasm";

// The real module with a fake canvas and a fake font of the device, whose glyphs are all 6 by 8.
const module = new WebAssembly.Module(
  gunzipSync(readFileSync(new URL("./ghostty-web.wasm.gz", import.meta.url), { encoding: null })),
);
let ghostty: GhosttyExports;
let drawn: { instances: number; vertices: number }[];
let glyphs: string[];
let next: number;

const bytes = (pointer: number, length: number) => new Uint8Array(ghostty.memory.buffer, pointer, length);
const read = (pointer: number, length: number) => new TextDecoder().decode(bytes(pointer, length));
function put(text: string | Uint8Array): [number, number] {
  const data = typeof text === "string" ? new TextEncoder().encode(text) : text;
  const pointer = ghostty.webAlloc(Math.max(1, data.length));
  bytes(pointer, data.length).set(data);
  return [pointer, data.length];
}
const write = (text: string) => ghostty.feed(...put(text));
const out = (pointer: number) => read(pointer, ghostty.outLen());
const key = (code: string, text = "", modifiers = 0, unshifted = text) =>
  out(ghostty.encodeKey(1, ...put(code), ...put(text), unshifted.codePointAt(0) ?? 0, modifiers, 0));

beforeEach(() => {
  drawn = [];
  glyphs = [];
  next = 0;
  const id = () => ++next;
  const nothing = () => undefined;
  ghostty = start(
    module,
    () => ({
      bufferCreate: id,
      bufferDelete: nothing,
      bufferAlloc: nothing,
      bufferWrite: nothing,
      textureCreate: id,
      textureDelete: nothing,
      textureWrite: nothing,
      texelsCreate: id,
      texelsWrite: nothing,
      programCreate: id,
      programDelete: nothing,
      programAttribute: nothing,
      passBegin: nothing,
      draw: (...values) => void drawn.push({ vertices: values[8], instances: values[9] }),
    }),
    () => ({
      hasFamily: () => 1,
      hasText: (_family, _length, style, text, length) =>
        Number(!!(style & 4) === /\p{Emoji_Presentation}/u.test(read(text, length))),
      metrics: (_family, _length, _style, pointer) =>
        new Float64Array(ghostty.memory.buffer, pointer, 7).set([0.6, 0.9, -0.2, 0.7, 0.5, 1, 1]),
      measure: (_family, _length, _style, _size, _text, _textLength, pointer) =>
        new Float64Array(ghostty.memory.buffer, pointer, 4).set([0, 0, 6, 8]),
      rasterize: (...values) => void glyphs.push(read(values[4], values[5])),
    }),
  );
  const [family, length] = put("Menlo");
  const [palette] = put(new Uint8Array(colors({ background: "#112233" }).buffer));
  expect(ghostty.init(family, length, 10, 2, palette, 20, 5)).toBe(1);
  ghostty.setScreenSize(400, 200);
});

describe("ghostty renderer", () => {
  it("measures a cell with the font of the device", () => {
    expect([ghostty.cellWidth(), ghostty.cellHeight()]).toEqual([12, 22]);
  });
  it("draws text, and each glyph only once", () => {
    write("hello");
    expect(ghostty.draw()).toBe(1);
    expect(glyphs.sort().join("")).toBe("ehlo");
    expect(drawn.some((each) => each.vertices === 4 && each.instances >= 5)).toBe(true);
    write("hell\x1b[7mo");
    ghostty.draw();
    expect(glyphs).toHaveLength(4);
  });
  it("gives a whole grapheme to the browser", () => {
    write("👩‍💻日e\u0301");
    ghostty.draw();
    expect(glyphs.sort()).toEqual(["e\u0301", "日", "👩‍💻"].sort());
  });
  it("draws boxes itself", () => {
    write("┌──┐█");
    ghostty.draw();
    expect(glyphs).toEqual([]);
    expect(drawn.some((each) => each.instances >= 5)).toBe(true);
  });
  it("holds a synchronized update until it ends", () => {
    write("\x1b[?2026hhalf");
    expect(ghostty.draw()).toBe(0);
    ghostty.endSynchronizedOutput();
    expect(ghostty.draw()).toBe(1);
  });
  it("encodes keys for the modes of the program", () => {
    expect(key("ArrowUp")).toBe("\x1b[A");
    expect(key("ArrowUp", "", 1)).toBe("\x1b[1;2A");
    expect(key("Enter")).toBe("\r");
    expect(key("Backspace")).toBe("\x7f");
    expect(key("Tab", "", 1)).toBe("\x1b[Z");
    expect(key("KeyC", "c", 4)).toBe("\x03");
    expect(key("KeyA", "a")).toBe("a");
    write("\x1b[?1h");
    expect(key("ArrowUp")).toBe("\x1bOA");
    write("\x1b[>1u");
    expect(key("Escape")).toBe("\x1b[27u");
  });
  it("encodes the mouse only for a program that asks for it", () => {
    const wheel = () => out(ghostty.encodeMouse(1, 4, 30, 30, 0, 0));
    expect(wheel()).toBe("");
    write("\x1b[?1000h\x1b[?1006h");
    expect(ghostty.mouseTracking()).toBe(1);
    expect(wheel()).toBe("\x1b[<64;3;2M");
  });
  it("selects words, rows and rows that scrolled away", () => {
    write("one two\r\nthree\r\n4\r\n5\r\n6\r\n7");
    expect(ghostty.viewportRow()).toBe(1);
    ghostty.selectRange(1, 5, 0, 5, 0);
    expect(out(ghostty.selectionText())).toBe("two");
    ghostty.selectRange(3, 0, 1, 0, 0);
    expect(out(ghostty.selectionText())).toBe("one two\nthree");
    ghostty.clearSelection();
    expect(out(ghostty.selectionText())).toBe("");
  });
  it("finds links but leaves the decision to the page", () => {
    write("\x1b]8;;https://a.example/x\x07here\x1b]8;;\x07 see https://b.example.");
    expect(out(ghostty.linkText(1, 0))).toBe("https://a.example/x");
    expect(out(ghostty.linkText(4, 0))).toBe("");
    expect(out(ghostty.linkText(12, 0))).toBe("https://b.example");
  });
  it("starts again after the browser takes the context", () => {
    write("a");
    ghostty.draw();
    ghostty.contextLost();
    drawn = [];
    write("b");
    ghostty.draw();
    expect(drawn).toEqual([]);
    expect(ghostty.contextRestored()).toBe(1);
    ghostty.draw();
    expect(drawn.some((each) => each.instances >= 2)).toBe(true);
  });
  it("takes the same focus twice", () => {
    for (const focused of [1, 1, 0, 0, 1]) ghostty.setFocus(focused);
    expect(ghostty.draw()).toBe(1);
  });
  it("bounds the grid and survives a hostile stream", () => {
    expect(ghostty.resize(65_535, 65_535)).toBe(1);
    expect([ghostty.cols(), ghostty.rows()]).toEqual([1000, 1000]);
    expect(ghostty.resize(0, 0)).toBe(1);
    expect(ghostty.resize(80, 24)).toBe(1);
    // Every byte sequence of a fixed generator, with many escape bytes.
    let seed = 7;
    const noise = Uint8Array.from({ length: 300_000 }, () => {
      seed = (seed * 1_103_515_245 + 12_345) & 0x7fffffff;
      const byte = (seed >> 16) & 0xff;
      return byte < 24 ? 0x1b : byte < 40 ? 0x5b : byte < 48 ? 0x5d : byte;
    });
    for (let at = 0; at < noise.length; at += 10_000) {
      ghostty.feed(...put(noise.subarray(at, at + 10_000)));
      ghostty.draw();
    }
    write("\x1b[999999999;999999999H\x1b[99999999b\x1b[99999999L\x1b[99999999@");
    write("\x1b_Ga=T,f=32,s=99999999,v=99999999;AAAA\x1b\\");
    write(`\x1b_Ga=T,t=f;${btoa("/etc/passwd")}\x1b\\`);
    ghostty.reset();
    write("ok");
    ghostty.draw();
    ghostty.selectRange(3, 0, 0, 0, 0);
    expect(out(ghostty.selectionText())).toBe("ok");
  });
});

describe("text for the browser", () => {
  it("puts back the variation selectors that pick the emoji font", () => {
    expect(presented("❤", 4)).toBe("❤\ufe0f");
    expect(presented("❤", 0)).toBe("❤\ufe0e");
    expect(presented("1\u20e3", 4)).toBe("1\ufe0f\u20e3");
    expect(presented("👍🏽", 4)).toBe("👍🏽");
    expect(presented("日", 0)).toBe("日");
  });
  it("reads theme colors", () => {
    const read = colors({ foreground: "#fff", background: "#102030", red: "rgb(1 2 3)" });
    expect([read[0], read[1], read[7]]).toEqual([0xffffff, 0x102030, 0xffffffff]);
    expect(read).toHaveLength(22);
  });
});
