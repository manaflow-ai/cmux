// l10n-allow-file: test fixture labels, not shipped UI.
// Leo, 2026-11-25: "we can't be letting important rfds like that take breaks unless I put in fleet wide
// pauses, esp when this is stuff that materially improves the app" (RFD 0167, orchestrator-16).
// Taking the pin read the live line's offsetTop and the row over it from the page: a second style and
// layout pass in each streamed frame of 16 orchestrator children (bench/orchestrator-16.bench.ts
// ORCH_LAYOUT=1, pinnedLiveLine.ts live.offsetTop, 12.7 ms/s). With the placement pass's own geometry
// (`PinPlaced`) a pass reads no row's box, and the pin draws exactly what the page read drew.
import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";
import {
  notePinPass,
  pinLiveLine,
  refreshPinned,
  type PinPlaced,
} from "../src/agent-session/acpmux/conversation/pinnedLiveLine";

function fixture() {
  const dom = new JSDOM(
    "<!doctype html><main><article data-row-id=a>Prompt</article><article data-row-id=b>Reply</article><article data-row-id=thinking-live>Thinking</article></main>",
  );
  const thread = dom.window.document.querySelector<HTMLElement>("main")!;
  const rows = [...thread.children] as HTMLElement[];
  const tops = [0, 100, 200];
  const heights = [100, 100, 40];
  let reads = 0;
  rows.forEach((node, index) => {
    node.className = "acpmux-row";
    Object.defineProperty(node, "offsetTop", {
      get: () => {
        reads += 1;
        return tops[index];
      },
    });
    Object.defineProperty(node, "offsetHeight", {
      get: () => {
        reads += 1;
        return heights[index];
      },
    });
    node.getAnimations = () => [];
  });
  thread.getAnimations = () => [];
  const ids = rows.map((row) => row.dataset.rowId!);
  const placed: PinPlaced = {
    indexOf: (id) => ids.indexOf(id),
    topAt: (index) => tops[index]!,
    heightAt: (index) => heights[index]!,
  };
  return {
    dom,
    thread,
    rows,
    placed,
    reads: () => reads,
    grow: (px: number) => {
      heights[1]! += px;
      tops[2]! += px;
    },
  };
}

async function run(usePlaced: boolean) {
  const { dom, thread, rows, placed, reads, grow } = fixture();
  const previous = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  globalThis.HTMLElement = dom.window.HTMLElement;
  const pass = () => {
    notePinPass(thread);
    pinLiveLine(thread, true, false, usePlaced ? placed : undefined);
    refreshPinned(thread);
  };
  try {
    thread.style.translate = "0 20px";
    pass();
    // The reply grows a line; the chase draws the thread back by it.
    grow(30);
    thread.style.translate = "0 50px";
    pass();
    // A token that leaves the line where it was keeps the pin.
    pass();
    return {
      reads: reads(),
      line: rows[2]!.style.translate,
      clip: rows[1]!.style.clipPath,
    };
  } finally {
    pinLiveLine(thread, false);
    await settleReact();
    if (previous) Object.defineProperty(globalThis, "HTMLElement", previous);
  }
}

test("a pin taken from the placement reads no row's box and draws what the page read drew", async () => {
  const page = await run(false);
  const fromPlacement = await run(true);
  expect(page.reads).toBeGreaterThan(0);
  expect(fromPlacement.reads).toBe(0);
  expect(fromPlacement.line).toBe(page.line);
  expect(fromPlacement.clip).toBe(page.clip);
  expect(fromPlacement.line).toBe("0 -30px");
  expect(fromPlacement.clip).toBe("inset(-4096px -4096px 30px -4096px)");
});

test("a size observer's refresh reads the page, and the next pass reads the placement again", async () => {
  const { dom, thread, placed, reads } = fixture();
  const previous = Object.getOwnPropertyDescriptor(globalThis, "HTMLElement");
  globalThis.HTMLElement = dom.window.HTMLElement;
  try {
    pinLiveLine(thread, true, false, placed);
    refreshPinned(thread);
    expect(reads()).toBe(0);
    refreshPinned(thread, true);
    const afterRefresh = reads();
    expect(afterRefresh).toBeGreaterThan(0);
    // Same place, same row over it: the pin is kept, read from the placement.
    pinLiveLine(thread, true, false, placed);
    refreshPinned(thread);
    expect(reads()).toBe(afterRefresh);
  } finally {
    pinLiveLine(thread, false);
    await settleReact();
    if (previous) Object.defineProperty(globalThis, "HTMLElement", previous);
  }
}, 10000);
