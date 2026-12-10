// The VS Code Minimap's painter (chatMinimap/paint.ts): the whole chat drawn into one canvas from the
// transcript's layout. A draw is bounded by the canvas's height, not by the number of rows: rows that
// land on the same device pixel line merge, and each kind is one path and one fill.
import { expect, test } from "bun:test";
import { fileURLToPath } from "node:url";
import type { AcpmuxRow, ConversationLayout } from "../src/agent-session/acpmux/model";
import {
  firstChangedRow,
  minimapKind,
  minimapScale,
  minimapView,
  paintMinimap,
  streamingRow,
  minimapReserve,
  minimapWidth,
  LINE_HEIGHT,
  LINE_PITCH,
  MAX_SCALE,
  MINIMAP_EDGE,
  MINIMAP_MAX_WIDTH,
  MINIMAP_MIN_PANE,
  MINIMAP_RESERVE,
  MINIMAP_WIDTH,
  MIN_VIEW,
  type MinimapContext,
} from "../src/agent-session/acpmux/chatMinimap/paint";
import { COMPUTER_USE_PREVIEW_WIDTH } from "../src/agent-session/acpmux/computerUse/computerUsePreview";

const row = (index: number, kind: string, text?: string): AcpmuxRow => ({
  id: `r${index}`,
  kind,
  text,
  version: 1,
  at: 1,
});
/// `count` turns: a prompt and a reply each, `height` px apiece.
function chat(count: number, height: number) {
  const rows = Array.from({ length: count * 2 }, (_, index) => row(index, index % 2 ? "assistant" : "user", "text"));
  const heights = Float64Array.from(rows, () => height);
  const tops = Float64Array.from(rows, (_, index) => index * height);
  const layout: ConversationLayout = { tops, heights, totalHeight: rows.length * height };
  return { rows, layout };
}
function recorder() {
  const calls = { rects: 0, fills: 0 };
  const none = () => {};
  const ctx = {
    setTransform: none,
    clearRect: none,
    beginPath: none,
    fillStyle: "",
    globalAlpha: 1,
    rect: () => void (calls.rects += 1),
    fill: () => void (calls.fills += 1),
  } as unknown as MinimapContext;
  return { ctx, calls };
}
const colors = { prompt: "#00f", reply: "#fff", tool: "#888" };

test("each row kind has its place; rows that draw nothing are skipped", () => {
  expect(minimapKind(row(0, "user"))).toBe("prompt");
  expect(minimapKind(row(0, "assistant", "hi"))).toBe("reply");
  expect(minimapKind(row(0, "assistant"))).toBeUndefined();
  expect(minimapKind(row(0, "activity"))).toBe("tool");
  expect(minimapKind(row(0, "date"))).toBeUndefined();
});

test("a short chat draws at 1/4 from the top; a long one fits the track", () => {
  expect(MAX_SCALE).toBe(1 / 4);
  expect(minimapScale(1000, 600)).toBe(MAX_SCALE);
  expect(minimapScale(100_000, 600)).toBeCloseTo(600 / (100_000 + 16), 8);
  const view = minimapView(50_000, 800, minimapScale(100_000, 600), 600);
  expect(view.height).toBeGreaterThanOrEqual(MIN_VIEW);
  expect(view.top + view.height).toBeLessThanOrEqual(600);
});

test("a 20,000-row chat draws about as many rectangles as a 2,000-row one: bounded by the canvas", () => {
  const draw = (turns: number) => {
    const { rows, layout } = chat(turns, 60);
    const { ctx, calls } = recorder();
    const scale = minimapScale(layout.totalHeight, 600);
    paintMinimap(ctx, rows, layout, { width: 56, height: 600, dpr: 2, scale, colors });
    return calls;
  };
  const small = draw(1000);
  const large = draw(10_000);
  expect(small.fills).toBe(3);
  expect(large.fills).toBe(3);
  // At most one rectangle per kind per device pixel line (600 px at 2x).
  expect(large.rects).toBeLessThanOrEqual(3 * 1200);
  expect(large.rects).toBeLessThan(small.rects * 1.5);
});

test("firstChangedRow finds the first row whose place, height or kind moved", () => {
  const { rows, layout } = chat(10, 60);
  expect(firstChangedRow(rows, layout, { rows, layout })).toBe(rows.length);
  const heights = layout.heights.slice();
  heights[7] = 90;
  expect(firstChangedRow(rows, { ...layout, heights }, { rows, layout })).toBe(7);
  const longer = [...rows, row(99, "user", "next")];
  expect(firstChangedRow(longer, layout, { rows, layout })).toBe(rows.length);
});

/// A recorder that keeps every rectangle.
function rects() {
  const all: { x: number; y: number; w: number; h: number }[] = [];
  const none = () => {};
  const ctx = {
    setTransform: none,
    clearRect: none,
    beginPath: none,
    fill: none,
    fillStyle: "",
    globalAlpha: 1,
    rect: (x: number, y: number, w: number, h: number) => void all.push({ x, y, w, h }),
  } as unknown as MinimapContext;
  return { ctx, all };
}
/// Rows of the given ids and kinds, each `height` px, laid out top to bottom.
function laid(rows: AcpmuxRow[], height = 80): { rows: AcpmuxRow[]; layout: ConversationLayout } {
  const heights = Float64Array.from(rows, () => height);
  const tops = Float64Array.from(rows, (_, index) => index * height);
  return { rows, layout: { tops, heights, totalHeight: rows.length * height } };
}
const named = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  text: "text",
  version: 1,
  at: 1,
  ...fields,
});
const options = { width: 56, height: 600, dpr: 2, scale: 1 / 8, colors };

test("a streaming reply is never painted: its place is the minimap's placeholder", () => {
  expect(minimapKind(named("a", "assistant", { streaming: true }))).toBeUndefined();
  const streaming = laid([named("u", "user"), named("a", "assistant", { streaming: true })], 400);
  const { ctx, all } = rects();
  paintMinimap(ctx, streaming.rows, streaming.layout, options);
  // Only the prompt: no reply line where the live reply is.
  expect(all.every((rect) => rect.x > 0)).toBe(true);
  expect(all.length).toBe(1);
});

test("a reply's lines keep their lengths when rows are inserted before it", () => {
  const replyLines = (rows: AcpmuxRow[]) => {
    const { layout } = laid(rows, 160);
    // The reply always sits at the same place, so only its index moves.
    const at = rows.findIndex((row) => row.id === "reply");
    const tops = layout.tops.slice();
    tops[at] = 160;
    const { ctx, all } = rects();
    paintMinimap(ctx, rows, { ...layout, tops }, options);
    return all.filter((rect) => rect.x === 0).map((rect) => rect.w);
  };
  const before = replyLines([named("u1", "user"), named("reply", "assistant")]);
  const after = replyLines([named("u0", "user"), named("u1", "user"), named("reply", "assistant")]);
  expect(before.length).toBeGreaterThan(3);
  expect(after).toEqual(before);
});

test("firstChangedRow sees a same-shaped row replaced, and a reply that stops streaming", () => {
  const { rows, layout } = laid([named("u1", "user"), named("a1", "assistant"), named("u2", "user")]);
  const swapped = [rows[0]!, named("other", "assistant"), rows[2]!];
  expect(firstChangedRow(swapped, layout, { rows, layout })).toBe(1);
  const live = [rows[0]!, named("a1", "assistant", { streaming: true }), rows[2]!];
  expect(firstChangedRow(rows, layout, { rows: live, layout })).toBe(1);
  // The same row as a new object (a token): no change.
  const copy = [rows[0]!, { ...rows[1]! }, rows[2]!];
  expect(firstChangedRow(copy, layout, { rows, layout })).toBe(rows.length);
});

test("streamingRow finds the live reply however many rows follow it, reading only the changed rows", () => {
  const live = (text: string) => named("a", "assistant", { text, streaming: true });
  const queued = Array.from({ length: 30 }, (_, index) => named(`q${index}`, "user", { text: `Later ${index}` }));
  const first = [named("u", "user"), live("one"), ...queued];
  // No change to go on: every row is read once.
  const at = streamingRow(first, undefined, undefined);
  expect(at).toBe(1);
  // A token: the reply's object changes; the rows from it on are read again.
  const second = [first[0]!, live("one two"), ...queued];
  expect(streamingRow(second, { rows: first, index: at }, { base: first, rows: second, from: 1 })).toBe(1);
  // Only a queued prompt at the end changed: the rows before it are not read.
  const third = [...second.slice(0, -1), named("q29", "user", { text: "Later, edited" })];
  const reads = { count: 0 };
  const counted = new Proxy(third, {
    get(target, key, receiver) {
      if (typeof key === "string" && /^\d+$/.test(key)) reads.count += 1;
      return Reflect.get(target, key, receiver);
    },
  });
  expect(
    streamingRow(counted, { rows: second, index: 1 }, { base: second, rows: counted, from: third.length - 1 }),
  ).toBe(1);
  expect(reads.count).toBe(0);
  // The same rows again (a scroll frame): the same answer, nothing read.
  expect(streamingRow(counted, { rows: counted, index: 1 }, undefined)).toBe(1);
  expect(reads.count).toBe(0);
  // The reply ends.
  const ended = [first[0]!, named("a", "assistant", { text: "one two" }), ...queued];
  expect(streamingRow(ended, { rows: second, index: 1 }, { base: second, rows: ended, from: 1 })).toBe(-1);
});

test("the strip is as wide as the right gutter allows, from 56 to 120 px, and absent when it cannot fit", () => {
  // Leo, 2026-11-05: "this vs code minimap is pretty sh***y it isn't very useful it's so small".
  expect([MINIMAP_WIDTH, MINIMAP_MAX_WIDTH, MIN_VIEW]).toEqual([56, 120, 24]);
  // The gutter minus 10 px on each side.
  expect(minimapWidth(75)).toBe(0);
  expect(minimapWidth(76)).toBe(56);
  expect(minimapWidth(100)).toBe(80);
  expect(minimapWidth(140)).toBe(120);
  expect(minimapWidth(400)).toBe(120);
});

test("with its room kept at the column's end, the strip is its full width in every pane from 600 px", async () => {
  // Chat Text Width's 800px column (#36342) left a 952-1080px pane a 56-120px strip and a narrower
  // pane none: the column's end keeps MINIMAP_RESERVE instead, as VS Code's minimap takes its own width.
  const { transcriptColumn } = await import("../src/agent-session/acpmux/model");
  expect(MINIMAP_RESERVE).toBe(MINIMAP_MAX_WIDTH + 2 * MINIMAP_EDGE);
  for (let pane = MINIMAP_MIN_PANE; pane <= 2400; pane += 20) {
    const column = transcriptColumn(pane, undefined, MINIMAP_RESERVE);
    expect(minimapWidth(column.insetEnd)).toBe(MINIMAP_MAX_WIDTH);
    // The column's start stays where it was.
    expect(column.inset).toBe(transcriptColumn(pane).inset);
  }
  // chatMinimap.css keeps the same room.
  const css = await Bun.file(
    new URL("../src/agent-session/acpmux/chatMinimap/chatMinimap.css", import.meta.url),
  ).text();
  // Only in a chat at least MINIMAP_MIN_PANE wide (its own width: one beside an artifact keeps its column).
  expect([minimapReserve(MINIMAP_MIN_PANE - 1), minimapReserve(MINIMAP_MIN_PANE)]).toEqual([0, MINIMAP_RESERVE]);
  expect(css).toContain(
    `--cv-inset-end: max(var(--cv-inset), clamp(0px, (100% - ${MINIMAP_MIN_PANE - 0.5}px) * 1000, ${MINIMAP_RESERVE}px));`,
  );
  expect(css).toContain("--cv-inset-end: max(var(--cv-inset), calc(var(--cu-preview-small) + 24px));");
  // The card's small width there is the one computerUsePreviewReserve counts with.
  const previewCss = await Bun.file(
    new URL("../src/agent-session/acpmux/computerUse/computerUsePreview.css", import.meta.url),
  ).text();
  const { min, share, max } = COMPUTER_USE_PREVIEW_WIDTH;
  expect(previewCss).toContain(`--cu-preview-small: clamp(${min}px, ${Math.round(share * 100)}vw, ${max}px);`);
  // The strip steps aside for the computer use preview card at the same corner.
  expect(css).toMatch(/\.acpmux-main\[data-cu-preview\] \.acpmux-chat-minimap \{\s*visibility: hidden;/);
  // Every band in the column ends where the column does (--cv-inset-end), so neither the strip nor the
  // computer use preview lies over it: a padding or margin whose right side is the start inset alone
  // fails here (Glob over the pane's CSS; galleries are fixtures).
  const values = (value: string) => {
    const parts: string[] = [];
    let depth = 0;
    let part = "";
    for (const char of value.trim()) {
      if (char === "(") depth += 1;
      if (char === ")") depth -= 1;
      if (char === " " && depth === 0) {
        if (part) parts.push(part);
        part = "";
      } else part += char;
    }
    if (part) parts.push(part);
    return parts;
  };
  const startOnly: string[] = [];
  // A file path, not the URL's: a checkout under a folder with a space reads "%20" in `pathname`.
  const root = fileURLToPath(new URL("../src/agent-session/acpmux/", import.meta.url));
  for (const file of new Bun.Glob("**/*.css").scanSync(root)) {
    if (file.endsWith(".gallery.css")) continue;
    const text = await Bun.file(root + file).text();
    for (const [, body] of text.matchAll(/\{([^{}]*)\}/g)) {
      for (const [, prop, value] of body!.matchAll(/(?:^|[;\s])(padding|margin)\s*:\s*([^;]+)/g)) {
        const right = values(value!.replace(/\s*,\s*/g, ",").replace(/\s*!important/, ""))[1];
        const startInset = right?.startsWith("var(--cv-inset,") || right === "var(--cv-inset)";
        // A longhand after it may give the right side the column's end.
        if (startInset && !new RegExp(`${prop}-right\\s*:\\s*var\\(--cv-inset-end`).test(body!))
          startOnly.push(`${file}: ${prop}: ${value!.trim()}`);
      }
    }
  }
  expect(startOnly).toEqual([]);
});

test("a reply draws as 2 px text lines every 4 px, as VS Code's minimap at scale 2", () => {
  expect([LINE_PITCH, LINE_HEIGHT]).toEqual([4, 2]);
  const reply = laid([named("u", "user"), named("a", "assistant")], 400);
  const { ctx, all } = rects();
  paintMinimap(ctx, reply.rows, reply.layout, { ...options, width: 120, scale: MAX_SCALE });
  const lines = all.filter((rect) => rect.x === 0);
  // A 400 px reply is 100 px on the map: 25 lines.
  expect(lines.length).toBe(25);
  expect(lines.every((rect) => rect.h === 2)).toBe(true);
  expect(lines[1]!.y - lines[0]!.y).toBe(4);
  expect(Math.max(...lines.map((rect) => rect.w))).toBeLessThanOrEqual(120 * 0.92);
});

test("a right rail sits on the wider strip's inner side; a left rail or no minimap reserves nothing", async () => {
  const { railEdgeReserve } = await import("../src/agent-session/acpmux/threadMinimap/useRailPlacement");
  expect(railEdgeReserve("right", true, 400)).toBe(120 + 10);
  expect(railEdgeReserve("right", true, 100)).toBe(80 + 10);
  expect(railEdgeReserve("right", true, 75)).toBe(0);
  expect(railEdgeReserve("right", false, 400)).toBe(0);
  expect(railEdgeReserve("left", true, 400)).toBe(0);
});
