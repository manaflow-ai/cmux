// The anchored list's word to the chat's frame budget: frames are read after the chat mounts, after
// the reader's input and after a commit that moves the rows, and not for fresh row objects that
// change none.
import { afterEach, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { importWithDom } from "../../../../test/support/importWithDom";
import type { AcpmuxRow } from "../model";

const { useListFrameBudget } = await importWithDom(() => import("./useListFrameBudget"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, [had: boolean, value: unknown]>();
/// Animation frames asked for and not yet run.
let frames = new Map<number, (time: number) => void>();
let frameId = 0;
let now = 0;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const page = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    requestAnimationFrame: (run: (time: number) => void) => {
      frameId += 1;
      frames.set(frameId, run);
      return frameId;
    },
    cancelAnimationFrame: (id: number) => void frames.delete(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(page)) saved.set(key, [key in scope, scope[key]]);
  Object.assign(scope, page);
  // The budget reads its frames from the node's own window.
  Object.assign(dom.window, {
    requestAnimationFrame: page.requestAnimationFrame,
    cancelAnimationFrame: page.cancelAnimationFrame,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await teardownDom(
    [...saved].map(([key, [had, value]]) => [key, had, value] as const),
    { window: dom?.window },
  );
  saved.clear();
  dom = undefined;
  frames = new Map();
});

/// Runs frames, 16 ms apart, until the budget asks for no more: the chat rests.
function rest() {
  for (let count = 0; count < 2_000 && frames.size > 0; count += 1) {
    const due = [...frames.values()];
    frames.clear();
    now += 16;
    for (const run of due) run(now);
  }
  expect(frames.size).toBe(0);
}

const rowsOf = (count: number, version = 1) =>
  Array.from({ length: count }, (_, index) => ({ id: `row-${index}`, kind: "assistant", version }) as AcpmuxRow);

async function mount() {
  const readers = new Set<() => void>();
  const engine = {
    watchReader(listener: () => void) {
      readers.add(listener);
      return () => void readers.delete(listener);
    },
  };
  let rows = rowsOf(3);
  function Probe({ value }: { value: readonly AcpmuxRow[] }) {
    const scroller = useRef<HTMLDivElement>(null);
    useListFrameBudget(engine, scroller, value);
    return <div ref={scroller} />;
  }
  const host = installDom();
  root = createRoot(host);
  const draw = (next = rows) => {
    rows = next;
    return act(async () => root!.render(<Probe value={rows} />));
  };
  await draw();
  return { readers, draw };
}

test("frames are read after the chat mounts, and no longer once it rests", async () => {
  await mount();
  expect(frames.size).toBe(1);
  rest();
});

test("the reader's input and a commit that moves the rows read frames again; fresh row objects do not", async () => {
  const page = await mount();
  rest();
  expect(page.readers.size).toBe(1);
  for (const reader of page.readers) reader();
  expect(frames.size).toBe(1);
  rest();
  await page.draw(rowsOf(3));
  expect(frames.size).toBe(0);
  await page.draw(rowsOf(4));
  expect(frames.size).toBe(1);
  rest();
  await page.draw(rowsOf(4, 2));
  expect(frames.size).toBe(1);
});

test("a list that goes stops watching the reader and reading frames", async () => {
  const page = await mount();
  await act(async () => root!.unmount());
  root = undefined;
  expect(page.readers.size).toBe(0);
  expect(frames.size).toBe(0);
});
