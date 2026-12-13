// The anchored list's client hook on a page: a send, Jump to latest, the return to the latest message
// from a window of the chat, and what the client hears of the view.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { importWithDom } from "../../../../test/support/importWithDom";
import type { ListGlide } from "./listEngine";
import type { ListClientProps, ListShown } from "./useListClient";

const { JUMP_CURVE } = await importWithDom(() => import("../threadMinimap/model"));
const { useListClient } = await importWithDom(() => import("./useListClient"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, [had: boolean, value: unknown]>();
/// Animation frames asked for and not yet run.
let frames: (() => void)[] = [];

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const page = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    requestAnimationFrame: (run: () => void) => frames.push(run),
    cancelAnimationFrame: (id: number) => void (frames[id - 1] = () => {}),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(page)) saved.set(key, [key in scope, scope[key]]);
  Object.assign(scope, page);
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
  frames = [];
});

const rows = ["a", "b", "c"].map(
  (id, index) => ({ id, kind: "user", version: 1, text: id, at: 10 + index }) as AcpmuxRow,
);

function mount(given: Partial<ListClientProps> = {}) {
  const engine = {
    pins: 0,
    following: true,
    shown: { first: 0, last: 2, rows, sessionId: "chat" } as ListShown | undefined,
    onScreen() {
      return this.shown;
    },
    /// The ride of each move to the end: undefined is a cut.
    rides: [] as (ListGlide | undefined)[],
    pin(glide?: ListGlide) {
      this.pins += 1;
      this.rides.push(glide);
      return true;
    },
  };
  const calls = { returns: 0, newer: 0, focus: 0, seen: [] as string[][], kept: [] as (string | null)[] };
  let props: ListClientProps = {
    sessionId: "chat",
    following: true,
    canLoadNewer: false,
    onSeenRows: (seen) => calls.seen.push(seen.map((row) => row.id)),
    onKeepFrom: (id) => calls.kept.push(id),
    onLoadNewer: async () => void (calls.newer += 1),
    onReturnToLatest: async () => void (calls.returns += 1),
    sends: 0,
    focusComposer: () => void (calls.focus += 1),
    ...given,
  };
  let hook!: ReturnType<typeof useListClient>;
  function Probe({ value }: { value: ListClientProps }) {
    hook = useListClient(engine, value);
    return null;
  }
  const host = installDom();
  root = createRoot(host);
  const draw = () => act(async () => root!.render(<Probe value={props} />));
  return {
    engine,
    calls,
    draw,
    update: (change: Partial<ListClientProps>) => {
      props = { ...props, ...change };
      return draw();
    },
    get hook() {
      return hook;
    },
    /// Runs the animation frames asked for so far.
    frame: () => {
      const due = frames;
      frames = [];
      for (const run of due) run();
    },
  };
}

test("a send puts the view at the latest message, and another chat's count does not", async () => {
  const page = mount({ sends: 3 });
  await page.draw();
  expect(page.engine.pins).toBe(0);
  await page.update({ sends: 4 });
  expect(page.engine.pins).toBe(1);
  await page.update({ sessionId: "other", sends: 9 });
  expect(page.engine.pins).toBe(1);
  await page.update({ sends: 10 });
  expect(page.engine.pins).toBe(2);
});

test("Jump to latest goes to the end, and a press by key leaves focus in the composer", async () => {
  const page = mount();
  await page.draw();
  page.hook.toLatest(false);
  expect([page.engine.pins, page.calls.focus, page.calls.returns]).toEqual([1, 0, 0]);
  page.hook.toLatest(true);
  expect([page.engine.pins, page.calls.focus]).toEqual([2, 1]);
});

test("Jump to latest rides its glide over rows the list holds, and cuts to rows it reads first; a send cuts", async () => {
  const glide: ListGlide = { viewports: 1, curve: JUMP_CURVE, ms: () => 200 };
  const page = mount();
  await page.draw();
  await act(async () => page.hook.toLatest(false, glide));
  expect(page.engine.rides).toEqual([glide]);
  await page.update({ sends: 1 });
  expect(page.engine.rides).toEqual([glide, undefined]);
  await page.update({ canLoadNewer: true });
  await act(async () => page.hook.toLatest(false, glide));
  await page.update({ canLoadNewer: false });
  expect(page.engine.rides).toEqual([glide, undefined, undefined]);
});

test("Jump to latest in a window of the chat reads the newest page first, then goes to its end", async () => {
  const page = mount({ following: false, canLoadNewer: true });
  await page.draw();
  page.hook.toLatest(true);
  expect([page.engine.pins, page.calls.returns, page.calls.focus]).toEqual([0, 1, 0]);
  await page.update({ canLoadNewer: false });
  expect([page.engine.pins, page.calls.focus]).toEqual([1, 1]);
  // Once: a later commit lands nothing again.
  await page.update({ sends: 0 });
  expect(page.engine.pins).toBe(1);
});

test("a send in a window of the chat reads the newest page first too", async () => {
  const page = mount({ following: false, canLoadNewer: true });
  await page.draw();
  await page.update({ sends: 1 });
  expect([page.engine.pins, page.calls.returns]).toEqual([0, 1]);
  await page.update({ canLoadNewer: false });
  expect(page.engine.pins).toBe(1);
});

test("a press that waits for the newest page does not land in another chat", async () => {
  const page = mount({ following: false, canLoadNewer: true });
  await page.draw();
  page.hook.toLatest(false);
  await page.update({ sessionId: "other", canLoadNewer: false });
  expect(page.engine.pins).toBe(0);
});

test("a reader who scrolls to the end of a window gets the newest page; a window made while following does not", async () => {
  const page = mount({ following: true, canLoadNewer: false });
  await page.draw();
  // A rail jump makes the window a frame before it scrolls: the view still follows.
  await page.update({ canLoadNewer: true });
  expect(page.calls.returns).toBe(0);
  await page.update({ following: false });
  await page.update({ following: true });
  expect(page.calls.returns).toBe(1);
});

test("the client hears the rows on screen and the row to keep from once a frame, and only a change", async () => {
  const page = mount();
  await page.draw();
  page.frame();
  expect(page.calls.seen).toEqual([["a", "b"]]);
  expect(page.calls.kept).toEqual(["a"]);
  page.hook.viewed();
  page.hook.viewed();
  page.frame();
  expect(page.calls.seen.length).toBe(1);
  page.engine.shown = { first: 1, last: 3, rows, sessionId: "chat" };
  page.engine.following = false;
  page.hook.viewed();
  page.frame();
  expect(page.calls.seen).toEqual([
    ["a", "b"],
    ["b", "c"],
  ]);
  expect(page.calls.kept).toEqual(["a", null]);
});

test("a list that let its rows go tells no row as seen, and tells the row to keep from at once, with no frame", async () => {
  const page = mount();
  await page.draw();
  page.frame();
  expect(page.calls.seen).toEqual([["a", "b"]]);
  expect(page.calls.kept).toEqual(["a"]);
  await page.update({ released: true });
  // A reply streams into the hidden page: the view the engine keeps follows it.
  page.engine.shown = { first: 1, last: 3, rows, sessionId: "chat" };
  page.hook.keepFrom();
  expect(page.calls.kept).toEqual(["a", "b"]);
  // The same row again tells nothing, and a frame that runs all the same (a listener changed) tells no seen row.
  page.hook.keepFrom();
  page.hook.viewed();
  page.frame();
  expect(page.calls.kept).toEqual(["a", "b"]);
  expect(page.calls.seen).toEqual([["a", "b"]]);
  // The rows are back: the rows on screen are told in the next frame.
  await page.update({ released: false });
  page.hook.viewed();
  page.frame();
  expect(page.calls.seen).toEqual([
    ["a", "b"],
    ["b", "c"],
  ]);
});

test("newer history is asked for only while the rows end before the latest message", async () => {
  const page = mount();
  await page.draw();
  void page.hook.nearEnd();
  expect(page.calls.newer).toBe(0);
  await page.update({ canLoadNewer: true });
  void page.hook.nearEnd();
  expect(page.calls.newer).toBe(1);
});
