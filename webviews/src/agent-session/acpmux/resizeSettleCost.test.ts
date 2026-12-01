// l10n-allow-file: geometry fixtures, not shipped UI.
// A resize's settle, and each frame of a live resize, visits the rows near the view and not the chat
// (Leo, 2026-11-18: "It's just text. It's literally just text."): the transcript's layout buffers
// record which rows the last layout placed at their one remembered height (conversation/layoutCarry.ts),
// and the next layout at a new width takes those rows unvisited. Before, the settle task of a
// 24,000-row chat ran 76-167 ms (bench/pane-resize-drag.bench.ts, 6000 turns), 45-70 ms of it this walk.
import { expect, test } from "bun:test";
import { importWithDom } from "../../../test/support/importWithDom";
const { layoutWork } = await importWithDom(() => import("../../chat/transcript/conversation/layoutCarry"));
const { latestMessageIndex } = await importWithDom(() => import("../../chat/transcript/conversation/messagePlacement"));
import type { AcpmuxRow, ConversationLayout, PreparedRow, RowHeights } from "../../chat/transcript/model";
const { LayoutBuffers, layoutConversation } = await importWithDom(() => import("../../chat/transcript/model"));
const { setCardOpen } = await importWithDom(() => import("../../chat/transcript/turnChanges/openStore"));

const row = (i: number, version = 1): AcpmuxRow => ({
  id: `r${i}`,
  version,
  at: 0,
  kind: i % 2 === 0 ? "user" : "assistant",
  text:
    i % 2 === 0
      ? `Question ${i}.${version}: what changed on the merged head?`
      : i % 5 === 3 && version % 2 === 0
        ? ""
        : `Answer ${i}.${version}: the checks are green, and ${"the lane wraps at a narrow width ".repeat(1 + (i % 4))}`,
});
const rows = (count: number): AcpmuxRow[] => Array.from({ length: count }, (_, i) => row(i));

/// A height that depends on the row and the width; some rows draw at 0 (no room, no gap).
const measure = (each: AcpmuxRow, width: number) => {
  const n = Number(each.id.slice(1));
  return n % 11 === 5 ? 0 : Math.ceil(12_000 / width) * 20 + (n % 3) * 4 + each.version;
};

/// One transcript: its rows' remembered heights, and (with `carry`) its layout buffers.
const transcript = (carry: boolean) => {
  const known: RowHeights = new WeakMap();
  const cache = new Map<string, PreparedRow>();
  const buffers = carry ? new LayoutBuffers() : undefined;
  let last: { rows: readonly AcpmuxRow[]; layout: ConversationLayout; width: number; partial: boolean } | undefined;
  return {
    /// As VirtualTranscript's estimate (transcript/liveEstimate.ts): the last layout is kept at its
    /// width when it is whole, a live frame reads it at another width, and after a width change or a
    /// live frame every row away from the view keeps its height (`near.all`).
    layout(chat: readonly AcpmuxRow[], width: number, view: { from: number; to: number }, live = false) {
      const sameWidth = last !== undefined && last.width === width;
      const resizing = live && last && !sameWidth ? { rows: last.rows, layout: last.layout, ...view } : undefined;
      const layout = layoutConversation(
        chat,
        width,
        cache,
        measure,
        known,
        sameWidth && !last!.partial ? last : undefined,
        "chat",
        resizing,
        last && (!sameWidth || last.partial) ? { ...view, all: true } : view,
        undefined,
        buffers,
      );
      const copy = {
        tops: Array.from(layout.tops),
        heights: Array.from(layout.heights),
        gaps: Array.from(layout.gaps ?? []),
        marks: Array.from(layout.marks ?? []),
        totalHeight: layout.totalHeight,
        tailGap: layout.tailGap,
        restBand: layout.restBand,
        remembered: layout.remembered === true,
        latestMessage: latestMessageIndex(layout),
      };
      last = { rows: chat, layout, width, partial: resizing !== undefined };
      return copy;
    },
  };
};

test("a settle at a new width visits the rows near the view, whatever the chat's length", () => {
  const visited = (count: number) => {
    const chat = rows(count);
    const pane = transcript(true);
    const view = { from: count - 120, to: count };
    pane.layout(chat, 800, view);
    const out: number[] = [];
    // The bench's drag: narrow, a hold, back wide, a hold, each a width the rows never had.
    for (const width of [640, 480, 320, 500, 900]) {
      const before = layoutWork.walked;
      pane.layout(chat, width, view);
      out.push(layoutWork.walked - before);
    }
    return out;
  };
  const small = visited(2_000);
  const large = visited(24_000);
  expect(large).toEqual(small);
  for (const each of large) expect(each).toBeLessThanOrEqual(120);
});

test("rows that arrived one at a time are not visited by a settle either", () => {
  const pane = transcript(true);
  let chat = rows(400);
  pane.layout(chat, 800, { from: 280, to: 400 });
  // A turn streams in: each row arrives, then grows twice (a new object at the same index).
  for (let index = 400; index < 1_000; index += 1) {
    chat = [...chat, row(index)];
    pane.layout(chat, 800, { from: index - 120, to: index + 1 });
    for (const version of [2, 3]) {
      chat = [...chat.slice(0, index), row(index, version)];
      pane.layout(chat, 800, { from: index - 120, to: index + 1 });
    }
  }
  const before = layoutWork.walked;
  pane.layout(chat, 640, { from: 880, to: 1_000 });
  expect(layoutWork.walked - before).toBeLessThanOrEqual(120);
});

test("a live resize's frame visits the rows near the view, whatever the chat's length", () => {
  const visited = (count: number) => {
    const chat = rows(count);
    const pane = transcript(true);
    const view = { from: count - 120, to: count };
    pane.layout(chat, 800, view);
    const before = layoutWork.walked;
    for (const width of [780, 760, 740, 720]) pane.layout(chat, width, view, true);
    return layoutWork.walked - before;
  };
  expect(visited(24_000)).toBe(visited(2_000));
  expect(visited(24_000)).toBeLessThanOrEqual(4 * 120);
});

test("a layout that takes rows unvisited places every row as one that visits them all", () => {
  // The same steps on two transcripts, one with layout buffers (rows carried) and one without (every
  // row visited): widths new and old, live frames, the view moved, rows appended, replaced and
  // removed, a row's open state changed, and the page's gap look changed.
  let chat = rows(600);
  const looks: Record<string, string> = {};
  const page = globalThis as { document?: unknown };
  const had = page.document;
  page.document = { documentElement: { dataset: looks } };
  try {
    equalOverSteps(chat, looks);
  } finally {
    if (had === undefined) delete page.document;
    else page.document = had;
  }
});

function equalOverSteps(chat: AcpmuxRow[], looks: Record<string, string>) {
  const carried = transcript(true);
  const walked = transcript(false);
  let seed = 7;
  const random = (below: number) => {
    seed = (seed * 1_103_515_245 + 12_345) & 0x7fffffff;
    return seed % below;
  };
  const widths = [800, 640, 480, 320, 500, 900, 720];
  let took = 0;
  for (let step = 0; step < 400; step += 1) {
    const from = random(Math.max(1, chat.length - 60));
    const view = { from, to: Math.min(chat.length, from + 20 + random(60)) };
    const width = widths[random(widths.length)]!;
    const what = random(10);
    if (what === 0) chat = [...chat, row(chat.length), row(chat.length + 1)];
    else if (what === 1) {
      const at = random(chat.length);
      chat = chat.map((each, index) => (index === at ? row(index, each.version + 1) : each));
    } else if (what === 2 && chat.length > 300) chat = chat.slice(0, chat.length - 1 - random(3));
    else if (what === 3) setCardOpen(`r${random(chat.length)}`, random(2) === 0);
    // The page's look changed (a gallery's `<html data-row-gap>`): nothing is taken from a layout made under another.
    else if (what === 4) looks.rowGap = looks.rowGap === "roomy" ? "tight" : "roomy";
    else if (what === 5 && random(3) === 0) looks.liveGap = looks.liveGap === "before" ? "slot8" : "before";
    const live = what >= 7;
    const before = layoutWork.carried;
    const a = carried.layout(chat, width, view, live);
    took += layoutWork.carried - before;
    const b = walked.layout(chat, width, view, live);
    expect(a).toEqual(b);
  }
  // The steps did take rows unvisited: the comparison is of the path under test.
  expect(took).toBeGreaterThan(10_000);
}
