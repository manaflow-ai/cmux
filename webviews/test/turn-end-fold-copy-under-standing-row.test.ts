// A turn-end fold's copy never draws its text through a kept row the fold draws at its place.
//
// Leo, 2026-11-11: "when the text comes in. esp when it's lagging, there's a breif moment where
// ther'es overlapping text between the sent out text (from you) and the subequent tool calls/thinking".
//
// agent-pane-stream-row-overlap's followed cases caught it on both engines, on and off since 11-20:
// the view follows the bottom of a long turn, so the turn's prompt and the reply above it are far
// above the view when the turn ends. The fold takes the work away, the content shrinks, and the follow
// brings those rows down into the view in one frame. Their start is outside the view, so the fold
// plays nothing on them (rule 1, turn-end-fold-row-out-of-view.test.ts): they stand at their places
// from the first frame. The copy of the folded reply starts in the view, where it was drawn, and its
// cover clip (`coverClip`) is what keeps it out from under the rows over it. That clip read those rows
// at their start, far above, where they are never drawn, so the copy drew whole through the prompt and
// "Worked for" (145 px of text) and the reply above drew 85 px into it.
//
// jsdom has no layout: each box is its inline `top` and `height`, the scroller's is the view, as
// turn-end-fold-row-out-of-view.test.ts lays them out. Each animation's keyframes are recorded.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { captureTurnEnd, playTurnEnd, settleTurnEnd } from "../src/agent-session/acpmux/conversation/turnEndFold";
import { LIVE_THINKING } from "../src/agent-session/acpmux/conversation/turns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const row = (id: string, kind: AcpmuxRow["kind"]): AcpmuxRow => ({ id, version: 1, at: 1, kind });

function page(view: { top: number; height: number }) {
  const dom = new JSDOM('<!doctype html><div class="acpmux-scroll"><main class="acpmux-thread"></main></div>', {
    pretendToBeVisual: true,
  });
  const { window } = dom;
  const proto = window.HTMLElement.prototype;
  Object.defineProperty(proto, "offsetTop", {
    configurable: true,
    get(this: HTMLElement) {
      return Number.parseFloat(this.style.top) || 0;
    },
  });
  Object.defineProperty(proto, "offsetHeight", {
    configurable: true,
    get(this: HTMLElement) {
      return Number.parseFloat(this.style.height) || 0;
    },
  });
  proto.getBoundingClientRect = function (this: HTMLElement) {
    const top = this.offsetTop;
    const height = this.offsetHeight;
    return { top, bottom: top + height, height, left: 0, right: 100, width: 100, x: 0, y: top, toJSON() {} };
  };
  const played: { node: HTMLElement; frames: Keyframe[] }[] = [];
  proto.animate = function (this: HTMLElement, frames: Keyframe[] | PropertyIndexedKeyframes | null) {
    played.push({ node: this, frames: Array.isArray(frames) ? frames : [] });
    return { finish() {}, cancel() {}, onfinish: null, oncancel: null } as unknown as Animation;
  };
  const scroller = window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
  scroller.style.top = `${view.top}px`;
  scroller.style.height = `${view.height}px`;
  let offset = 0;
  Object.defineProperty(scroller, "scrollTop", {
    configurable: true,
    get: () => offset,
    set: (value: number) => {
      offset = value;
    },
  });
  const thread = window.document.querySelector<HTMLElement>(".acpmux-thread")!;
  const draw = (id: string, kind: string, top: number, height: number) => {
    const node = window.document.createElement("article");
    node.className = `acpmux-row acpmux-${kind}`;
    node.dataset.rowId = id;
    node.style.top = `${top}px`;
    node.style.height = `${height}px`;
    node.textContent = `${kind} ${id}`;
    thread.append(node);
    return node;
  };
  return { dom, scroller, thread, draw, played };
}

/// The band of `copy` its first frame draws: its box at its start translate, less its clip's insets.
function firstFrameInk(played: { node: HTMLElement; frames: Keyframe[] }[], copy: HTMLElement) {
  const own = played.filter((entry) => entry.node === copy);
  expect(own.length, "the copy plays its fold").toBeGreaterThan(0);
  let y = 0;
  let clipTop = 0;
  let clipBottom = 0;
  for (const { frames } of own) {
    const first = frames[0] ?? {};
    const translate =
      typeof first.translate === "string" ? Number.parseFloat(first.translate.split(" ")[1] ?? "") : NaN;
    if (Number.isFinite(translate)) y = translate;
    const inset = typeof first.clipPath === "string" ? /^inset\(([^)]*)\)/.exec(first.clipPath) : null;
    if (inset) {
      const sides = inset[1]!.split(/\s+/).map((side) => Number.parseFloat(side) || 0);
      clipTop = Math.max(clipTop, sides[0] ?? 0);
      clipBottom = Math.max(clipBottom, sides[2] ?? 0);
    }
  }
  const top = copy.offsetTop + y;
  return { top: top + clipTop, bottom: top + copy.offsetHeight - clipBottom };
}

test("a folded reply's copy draws nothing inside the kept rows the follow brought into the view", () => {
  const sheet = page({ top: 300, height: 300 });
  // A long turn read at its bottom: its prompt and the reply over it far above the view.
  sheet.draw("earlier", "assistant", 0, 40);
  sheet.draw("prompt", "user", 40, 40);
  // In the view: the reply's first part, which the swap folds into the closed turn, and the live line.
  sheet.draw("part", "assistant", 320, 100);
  sheet.draw(LIVE_THINKING, "thinking", 420, 22);
  const capture = captureTurnEnd(
    sheet.thread,
    sheet.scroller,
    [row("earlier", "assistant"), row("prompt", "user")],
    "chat",
  );
  expect(capture?.silent).toBeUndefined();
  const copy = capture!.rows.find((entry) => entry.id === "part")?.copy;
  expect(copy).toBeDefined();
  // The swap: the work is gone and the follow brings the kept rows down into the view in one frame.
  sheet.thread.replaceChildren();
  const earlier = sheet.draw("earlier", "assistant", 270, 70);
  const prompt = sheet.draw("prompt", "user", 340, 60);
  const fold = playTurnEnd(sheet.thread, capture!, "chat", sheet.scroller);
  try {
    expect(fold).toBeDefined();
    const animated = new Set(sheet.played.map((entry) => entry.node));
    // Their start is outside the view: they stand at their places, unanimated (rule 1).
    expect(animated.has(earlier), "the reply over the prompt").toBe(false);
    expect(animated.has(prompt), "the prompt").toBe(false);
    // The copy starts where it was drawn, in the view, and draws none of its text in their boxes.
    const ink = firstFrameInk(sheet.played, copy!);
    for (const [name, node] of [
      ["the reply over the prompt", earlier],
      ["the prompt", prompt],
    ] as const) {
      const overlap = Math.min(ink.bottom, node.offsetTop + node.offsetHeight) - Math.max(ink.top, node.offsetTop);
      expect(Math.max(0, overlap), `the copy's first frame inside ${name}`).toBeLessThan(0.5);
    }
  } finally {
    if (fold) settleTurnEnd(sheet.thread, fold);
    sheet.dom.window.close();
  }
});
