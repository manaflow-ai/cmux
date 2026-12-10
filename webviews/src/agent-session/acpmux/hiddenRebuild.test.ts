// HIDDEN-REBUILD: a hidden chat page that grew live hands its state over and reloads (hiddenRebuild.ts).
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import type { HiddenRebuildTimers } from "./hiddenRebuild";
import { importWithDom } from "../../../test/support/importWithDom";

const { SWAP_HANDOFF_KEY } = await importWithDom(() => import("../../pages/shared/swapHandoff"));
const { drawnAwayScript } = await importWithDom(() => import("../../../test/support/drawnAwayScript"));
const { askHostSight, installHiddenRebuild, LAST_REBUILD_KEY, noteWireFrame, resetHiddenRebuild } = await importWithDom(
  () => import("./hiddenRebuild"),
);

const page = (body = "") => {
  const view = new JSDOM(`<!doctype html><head></head><body>${body}</body>`, {
    url: "http://cmux-page.localhost/agent/index.html",
    pretendToBeVisual: true,
  }).window as unknown as Window;
  let state: DocumentVisibilityState = "visible";
  Object.defineProperty(view.document, "visibilityState", { configurable: true, get: () => state });
  const hide = (hidden: boolean) => {
    state = hidden ? "hidden" : "visible";
    view.document.dispatchEvent(new (view as unknown as typeof globalThis).Event("visibilitychange"));
  };
  return { view, hide };
};

// Timers driven by hand: `run()` fires every one due, as the page's clock passing its delay would.
const manual = () => {
  let next = 1;
  const due = new Map<number, () => void>();
  const timers: HiddenRebuildTimers = {
    set: (run) => {
      due.set(next, run);
      return next++;
    },
    clear: (id) => void due.delete(id),
  };
  // Then lets the host's answers (askHost's promises) settle, as the page's event loop would.
  const run = async () => {
    const now = [...due.values()];
    due.clear();
    for (const fire of now) fire();
    for (let i = 0; i < 5; i++) await Promise.resolve();
  };
  return { timers, run };
};
const grow = (n: number) => {
  for (let i = 0; i < n; i++) noteWireFrame();
};

afterEach(() => resetHiddenRebuild());

test("a hidden page that grew rebuilds once, handing its state over", async () => {
  const { view, hide } = page();
  const clock = manual();
  let reloads = 0;
  const stop = installHiddenRebuild(view.document, {
    grownFrames: 10,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => reloads++,
    timers: clock.timers,
  });
  grow(10);
  hide(true);
  await clock.run();
  expect(reloads).toBe(1);
  expect(view.sessionStorage.getItem(SWAP_HANDOFF_KEY)).not.toBeNull();
  expect(Number(view.sessionStorage.getItem(LAST_REBUILD_KEY))).toBeGreaterThan(0);
  // The next look is within the gap: no second rebuild.
  hide(false);
  hide(true);
  await clock.run();
  expect(reloads).toBe(1);
  stop();
});

test("a small page, a shown page, and one that holds an edit keep their document", async () => {
  const small = page();
  const clock = manual();
  let reloads = 0;
  const reload = () => reloads++;
  const stopSmall = installHiddenRebuild(small.view.document, {
    grownFrames: 10,
    hiddenMs: 5,
    recheckMs: 5,
    reload,
    timers: clock.timers,
  });
  grow(5);
  small.hide(true);
  await clock.run();
  expect(reloads).toBe(0);
  stopSmall();

  const shown = page();
  const stopShown = installHiddenRebuild(shown.view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload,
    timers: clock.timers,
  });
  shown.hide(true);
  shown.hide(false);
  await clock.run();
  expect(reloads).toBe(0);
  stopShown();

  const edited = page(`<input value="half typed">`);
  const stopEdited = installHiddenRebuild(edited.view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload,
    timers: clock.timers,
  });
  edited.hide(true);
  await clock.run();
  expect(reloads).toBe(0);
  // The edit goes: the next look rebuilds.
  (edited.view.document.querySelector("input") as HTMLInputElement).value = "";
  (edited.view.document.querySelector("input") as HTMLInputElement).defaultValue = "";
  await clock.run();
  expect(reloads).toBe(1);
  stopEdited();
});

test("a scroller the page puts back itself does not hold it; one it would lose holds it, said once", async () => {
  // The prompt rail's list scrolls itself to follow the transcript (threadMinimap/ThreadMinimap.tsx): it is marked
  // kept, so a grown hidden chat with an overflowing rail rebuilds. An unmarked scrolled element still holds it.
  const { view, hide } = page(
    `<ol class="rail" data-cmux-swap-scroll="kept" style="height:10px;overflow:auto"></ol><div class="free"></div>`,
  );
  const clock = manual();
  let reloads = 0;
  const said: string[] = [];
  const info = console.info;
  console.info = (line: string) => void said.push(line);
  try {
    const free = view.document.querySelector(".free") as HTMLElement;
    let freeTop = 40;
    Object.defineProperty(free, "scrollTop", { configurable: true, get: () => freeTop });
    const rail = view.document.querySelector(".rail") as HTMLElement;
    Object.defineProperty(rail, "scrollTop", { configurable: true, get: () => 300 });
    const stop = installHiddenRebuild(view.document, {
      grownFrames: 1,
      hiddenMs: 5,
      recheckMs: 5,
      reload: () => reloads++,
      timers: clock.timers,
    });
    grow(1);
    hide(true);
    await clock.run();
    await clock.run();
    expect(reloads).toBe(0);
    expect(said.filter((line) => line.startsWith("cmux.hiddenRebuildHeld scroll"))).toHaveLength(1);
    freeTop = 0;
    await clock.run();
    expect(reloads).toBe(1);
    stop();
  } finally {
    console.info = info;
  }
});

test("a page parked drawn keeps its document until the engine stops drawing it", async () => {
  // The host's own drawn-away script (PageWebView+DrawnAway.swift): the page reads hidden, the engine
  // still draws it, and the pane shows what it draws the moment it takes the tab back.
  const view = new JSDOM("<!doctype html><body></body>", {
    url: "http://cmux-page.localhost/agent/index.html",
    runScripts: "outside-only",
    pretendToBeVisual: true,
  }).window as unknown as Window & typeof globalThis & { eval: (code: string) => unknown };
  let engine: DocumentVisibilityState = "visible";
  Object.defineProperty(view.Document.prototype, "visibilityState", { configurable: true, get: () => engine });
  const clock = manual();
  let reloads = 0;
  const stop = installHiddenRebuild(view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => reloads++,
    timers: clock.timers,
  });
  grow(5);
  view.eval(drawnAwayScript(true));
  expect(view.document.visibilityState).toBe("hidden");
  await clock.run();
  expect(reloads).toBe(0);
  // The parking lets it go hidden for real (past its keep): now it rebuilds.
  engine = "hidden";
  view.document.dispatchEvent(new view.Event("visibilitychange"));
  await clock.run();
  expect(reloads).toBe(1);
  stop();
});

test("a page the host says is in sight keeps its document, however often it reads hidden", async () => {
  // Leo, 2026-11-29: "every now and then the entire chat re-renders". CEF flaps visibilityState hidden and
  // visible within ms on his Mac: the page reads hidden while the person still sees it. The host's answer wins.
  const shown = page();
  const clock = manual();
  let reloads = 0;
  let inSight = true;
  const asks: number[] = [];
  const stop = installHiddenRebuild(shown.view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => reloads++,
    timers: clock.timers,
    askHost: async () => {
      asks.push(1);
      return inSight;
    },
  });
  grow(5);
  for (let i = 0; i < 4; i++) {
    shown.hide(true);
    await clock.run();
    await clock.run();
  }
  expect(asks.length).toBeGreaterThan(0);
  expect(reloads).toBe(0);
  expect(shown.view.sessionStorage.getItem(SWAP_HANDOFF_KEY)).toBeNull();
  // A failed ask keeps the page too.
  const failing = page();
  const stopFailing = installHiddenRebuild(failing.view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => reloads++,
    timers: clock.timers,
    askHost: () => Promise.reject(new Error("host gone")),
  });
  failing.hide(true);
  await clock.run();
  expect(reloads).toBe(0);
  stopFailing();
  // Out of sight for real: it rebuilds.
  inSight = false;
  await clock.run();
  expect(reloads).toBe(1);
  stop();
});

test("a page that comes back while the host answers keeps its document", async () => {
  const { view, hide } = page();
  const clock = manual();
  let reloads = 0;
  let answer: (inSight: boolean) => void = () => undefined;
  const stop = installHiddenRebuild(view.document, {
    grownFrames: 1,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => reloads++,
    timers: clock.timers,
    askHost: () => new Promise((resolve) => (answer = resolve)),
  });
  grow(5);
  hide(true);
  await clock.run();
  hide(false);
  answer(false);
  await clock.run();
  expect(reloads).toBe(0);
  stop();
});

test("a host without the sight op leaves the page to its own visibility; a failed ask is said once", async () => {
  // grown x5 at 3a0cba28 (run 46589731116): the dev host (dev-host/host.ts, every browser tab and chat-100k-flat's
  // pages) answered the sight ask "native.unsupported", which read as a failed ask: 4 grown pages, 0 rebuilds, no hold.
  const refusing = (code: string) => ({
    call: () => Promise.reject(Object.assign(new Error(`cmux.page.sight needs the cmux host`), { code })),
  });
  expect(await askHostSight(refusing("native.unsupported"))).toBeNull();
  expect(await askHostSight(refusing("cmux.protocol.unknown_op"))).toBeNull();
  expect(await askHostSight(null)).toBeNull();
  await expect(askHostSight(refusing("native.failed"))).rejects.toThrow();
  expect(await askHostSight({ call: async <R>() => ({ inSight: false }) as R })).toBe(false);

  const { view, hide } = page();
  const clock = manual();
  const said: string[] = [];
  const info = console.info;
  console.info = (line: string) => void said.push(line);
  try {
    const stop = installHiddenRebuild(view.document, {
      grownFrames: 1,
      hiddenMs: 5,
      recheckMs: 5,
      reload: () => undefined,
      timers: clock.timers,
      askHost: () => Promise.reject(new Error("host gone")),
    });
    grow(5);
    hide(true);
    for (let i = 0; i < 3; i++) await clock.run();
    stop();
  } finally {
    console.info = info;
  }
  expect(said.filter((line) => line.startsWith("cmux.hiddenRebuildHeld sight"))).toHaveLength(1);
});

test("a page that stayed hidden frees its memory caches once, and again after it was shown", async () => {
  const { view, hide } = page();
  const clock = manual();
  let trims = 0;
  const stop = installHiddenRebuild(view.document, {
    grownFrames: 1_000_000,
    hiddenMs: 5,
    recheckMs: 5,
    reload: () => undefined,
    timers: clock.timers,
    trim: () => trims++,
  });
  hide(true);
  await clock.run();
  await clock.run();
  expect(trims).toBe(1);
  hide(false);
  await clock.run();
  expect(trims).toBe(1);
  hide(true);
  await clock.run();
  expect(trims).toBe(2);
  stop();
});
