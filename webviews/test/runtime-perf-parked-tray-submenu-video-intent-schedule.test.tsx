import { afterAll, afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, createElement, type ReactElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { subagentListing } from "../src/agent-session/acpmux/backgroundTasks/listedSubagents";
import { aimsAt, keepOrder, useSubmenu } from "../src/agent-session/acpmux/cascadeSubmenu";
import { PlaybackBar } from "../src/agent-session/acpmux/chips/VideoPlayback";
import { commandLikeness, isMultiline } from "../src/agent-session/acpmux/newtab/commandIntent";
import { TrayPullTab } from "../src/agent-session/acpmux/subagents/TrayPullTab";
import { currentToolCards, setToolCards } from "../src/agent-session/acpmux/toolCards/toolCardStore";
import { insetCrop, shownBox } from "../src/layout/boxSample";
import { customDensities, duplicate, parseExport, PRESETS, uniqueID } from "../src/pages/settings/density";
import {
  MAX_REMEMBERED,
  RECENT_WALLPAPERS_STORAGE_KEY,
  readRecentWallpapers,
  rememberPick,
  shelfMiddle,
} from "../src/pages/settings/recentWallpapers";
import { afterPaint } from "../src/protocol/intents/schedule";
import { teardownDom } from "./support/domTeardown";

const PAGE_HIDDEN_ATTR = "data-cmux-page-hidden";

const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});

const scope = globalThis as Record<string, unknown>;
const saved: Array<[string, boolean, unknown]> = [];
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  HTMLVideoElement: dom.window.HTMLVideoElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MutationObserver: dom.window.MutationObserver,
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const [key, value] of Object.entries(replacements)) {
  saved.push([key, key in scope, scope[key]]);
  scope[key] = value;
}

const cleanups: Array<() => void> = [];

afterEach(() => {
  while (cleanups.length > 0) cleanups.pop()?.();
  document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
  window.localStorage.clear();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

async function flushMicrotasks(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

function mount(element: ReactElement): { container: HTMLDivElement; unmount: () => void } {
  const container = document.createElement("div");
  document.body.appendChild(container);
  let root: Root | undefined;
  act(() => {
    root = createRoot(container);
    root.render(element);
  });
  const unmount = () => {
    act(() => {
      root?.unmount();
    });
    container.remove();
  };
  cleanups.push(unmount);
  return { container, unmount };
}

function installRafStub() {
  const prevRaf = globalThis.requestAnimationFrame;
  const prevCaf = globalThis.cancelAnimationFrame;
  const prevWinRaf = window.requestAnimationFrame;
  const prevWinCaf = window.cancelAnimationFrame;

  let nextId = 1;
  const queued = new Map<number, FrameRequestCallback>();
  const cancelled: number[] = [];

  const raf = ((cb: FrameRequestCallback) => {
    const id = nextId++;
    queued.set(id, cb);
    return id;
  }) as typeof requestAnimationFrame;
  const caf = ((id: number) => {
    if (queued.delete(id)) cancelled.push(id);
  }) as typeof cancelAnimationFrame;

  globalThis.requestAnimationFrame = raf;
  globalThis.cancelAnimationFrame = caf;
  window.requestAnimationFrame = raf;
  window.cancelAnimationFrame = caf;

  cleanups.push(() => {
    globalThis.requestAnimationFrame = prevRaf;
    globalThis.cancelAnimationFrame = prevCaf;
    window.requestAnimationFrame = prevWinRaf;
    window.cancelAnimationFrame = prevWinCaf;
  });

  const runOneBatch = () => {
    const entries = [...queued.entries()];
    queued.clear();
    for (const [, cb] of entries) cb(performance.now());
  };

  return { queued, cancelled, runOneBatch };
}

function referenceKeepOrder(previous: readonly string[], next: readonly string[]): readonly string[] {
  const present = new Set(next);
  const out = previous.filter((value) => present.has(value));
  const placed = new Set(out);
  next.forEach((value, index) => {
    if (placed.has(value)) return;
    let at = 0;
    for (let before = index - 1; before >= 0; before--) {
      const found = out.indexOf(next[before]!);
      if (found >= 0) {
        at = found + 1;
        break;
      }
    }
    out.splice(at, 0, value);
    placed.add(value);
  });
  return out.length === previous.length && out.every((value, index) => value === previous[index]) ? previous : out;
}

describe("PR #2aw parked-tab rAF/observer deferral and cancel-on-abort", () => {
  test("TrayPullTab defers mount rAF chain while parked, cancels mid-chain on hide, and catches up on reveal", async () => {
    const stub = installRafStub();

    document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
    const view = mount(createElement(TrayPullTab, { chat: "c1", waiting: 1, running: 2, side: "middle" }));

    const root = view.container.querySelector(".acpmux-tray-pull") as HTMLElement;
    const button = view.container.querySelector("button") as HTMLButtonElement;
    expect(root.dataset.drawn).toBeUndefined();
    expect(stub.queued.size).toBe(0);
    expect(button.getAttribute("aria-label")?.includes(" · ")).toBe(true);

    // Reveal queues rAF #1.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);

    // Run rAF #1 -> queues rAF #2, then park before rAF #2 runs.
    await act(async () => {
      stub.runOneBatch();
    });
    expect(stub.queued.size).toBe(1);
    expect(root.dataset.drawn).toBeUndefined();

    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);

    // Reveal again -> runs both frames -> marks drawn.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    await act(async () => {
      stub.runOneBatch();
    });
    expect(stub.queued.size).toBe(1);
    await act(async () => {
      stub.runOneBatch();
    });
    expect(stub.queued.size).toBe(0);
    expect(root.dataset.drawn).toBe("true");
  });

  test("useSubmenu cancels focus rAF on close and defers focus rAF while parked", async () => {
    const stub = installRafStub();

    let api: ReturnType<typeof useSubmenu> | undefined;
    function Harness() {
      const submenu = useSubmenu("test-submenu");
      api = submenu;
      return createElement("div", { ref: submenu.body }, createElement("input", { ref: submenu.input }));
    }

    mount(createElement(Harness));

    // Open with focus while visible, then close before rAF runs -> rAF must be cancelled.
    act(() => {
      api!.open(true);
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      api!.close();
    });
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);

    // Open while parked -> schedules no rAF until revealed.
    document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
    await flushMicrotasks();
    act(() => {
      api!.open(true);
    });
    expect(stub.queued.size).toBe(0);

    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(stub.queued.size).toBe(1);
    act(() => {
      stub.runOneBatch();
    });
    expect(document.activeElement).toBe(api!.input.current);
  });

  test("PlaybackBar defers video timeupdate/loop sync while parked and catches up on reveal", async () => {
    const video = document.createElement("video");
    Object.defineProperty(video, "duration", { value: 10, configurable: true });
    let currentTime = 1;
    Object.defineProperty(video, "currentTime", {
      get: () => currentTime,
      set: (v: number) => {
        currentTime = v;
      },
      configurable: true,
    });
    document.body.appendChild(video);
    cleanups.push(() => video.remove());

    const videos = () => [video];
    const view = mount(createElement(PlaybackBar, { videos, transport: true }));

    const scrub = () => view.container.querySelector(".cv-playback__scrub") as HTMLInputElement;
    expect(scrub().value).toBe("1");

    // Park the page and fire timeupdate: UI stays deferred while parked.
    await act(async () => {
      document.documentElement.setAttribute(PAGE_HIDDEN_ATTR, "1");
      await flushMicrotasks();
    });
    currentTime = 4;
    await act(async () => {
      video.dispatchEvent(new Event("timeupdate"));
      await flushMicrotasks();
    });
    expect(scrub().value).toBe("1");

    // Reveal catches up immediately.
    await act(async () => {
      document.documentElement.removeAttribute(PAGE_HIDDEN_ATTR);
      await flushMicrotasks();
    });
    expect(scrub().value).toBe("4");
  });

  test("afterPaint cancels queued rAF on cancel() and AbortSignal abort()", () => {
    const stub = installRafStub();
    let ran = 0;

    const cancel = afterPaint(() => {
      ran++;
    });
    expect(stub.queued.size).toBe(1);
    cancel();
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(1);

    const controller = new AbortController();
    afterPaint(() => {
      ran++;
    }, controller.signal);
    expect(stub.queued.size).toBe(1);
    controller.abort();
    expect(stub.queued.size).toBe(0);
    expect(stub.cancelled.length).toBe(2);

    // Already-aborted signal schedules zero frames.
    afterPaint(() => {
      ran++;
    }, controller.signal);
    expect(stub.queued.size).toBe(0);
    expect(ran).toBe(0);
  });
});

describe("PR #2aw O(N) keepOrder, keystroke commandIntent, stores, density, wallpapers, and boxSample", () => {
  test("cascadeSubmenu keepOrder matches reference oracle across distinct & duplicate inputs and aimsAt geometry", () => {
    const stable = ["a", "b", "c"];
    expect(keepOrder(stable, ["a", "b", "c"])).toBe(stable);
    expect(keepOrder(["b", "a"], ["a", "x", "y", "b", "z"])).toEqual(["b", "z", "a", "x", "y"]);
    expect(keepOrder(["b", "a"], ["x", "a", "y", "a", "z"])).toEqual(
      referenceKeepOrder(["b", "a"], ["x", "a", "y", "a", "z"]),
    );

    // Deterministic PRNG differential fuzz (distinct + duplicate sequences)
    let seed = 0x51a7c3;
    const rand = (n: number) => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed % n;
    };
    const alphabet = ["m0", "m1", "m2", "m3", "m4", "m5", "m6", "m7", "m8", "m9"];
    for (let trial = 0; trial < 80; trial++) {
      const allowDups = trial >= 50;
      const makeList = () => {
        const len = rand(8);
        const out: string[] = [];
        for (let i = 0; i < len; i++) {
          const v = alphabet[rand(alphabet.length)]!;
          if (allowDups || !out.includes(v)) out.push(v);
        }
        return out;
      };
      const prev = makeList();
      const next = makeList();
      expect(keepOrder(prev, next)).toEqual(referenceKeepOrder(prev, next));
    }

    const box = { left: 100, top: 20, right: 200, bottom: 120 };
    expect(aimsAt({ x: 50, y: 70 }, { x: 80, y: 75 }, box)).toBe(true);
    expect(aimsAt({ x: 50, y: 70 }, { x: 40, y: 70 }, box)).toBe(false);
    expect(aimsAt({ x: 50, y: 70 }, { x: 50, y: 70 }, box)).toBe(false);
    expect(aimsAt({ x: 150, y: 10 }, { x: 150, y: 60 }, box)).toBe(true);
  });

  test("commandIntent commandLikeness & isMultiline preserve keystroke classification", () => {
    expect(commandLikeness("sudo FOO=1 git status")).toBe("command");
    expect(commandLikeness("open .")).toBe("command");
    expect(commandLikeness("open the settings")).toBe("prose");
    expect(commandLikeness("claude")).toBe("agent");
    expect(commandLikeness("claude --version")).toBe("command");
    expect(commandLikeness("mytool --flag")).toBe("maybe");
    expect(commandLikeness("custom-run", { recent: ["custom-run"] })).toBe("command");
    expect(commandLikeness("which file handles /api?")).toBe("prose");
    expect(isMultiline("a\nb")).toBe(true);
    expect(isMultiline("  single line  ")).toBe(false);
  });

  test("toolCardStore & listedSubagents filter malformed items without wrapper allocations", () => {
    setToolCards([
      null,
      { id: "bad", state: "nope", text: "x" },
      {
        id: "card-1",
        state: "ask",
        text: "Proceed?",
        actions: [{ id: "ok", title: "Allow", hint: "Enter", submitsInput: true, check: false }, { bad: true }],
        input: { placeholder: "Token", secure: true, maxBytes: 64 },
      },
    ]);
    const first = currentToolCards();
    expect(first.length).toBe(1);
    expect(first[0]!.actions).toEqual([{ id: "ok", title: "Allow", hint: "Enter", submitsInput: true, check: false }]);
    expect(first[0]!.input).toEqual({ placeholder: "Token", secure: true, maxBytes: 64 });
    // Repeating identical payload preserves snapshot reference.
    setToolCards([
      {
        id: "card-1",
        state: "ask",
        text: "Proceed?",
        actions: [{ id: "ok", title: "Allow", hint: "Enter", submitsInput: true, check: false }],
        input: { placeholder: "Token", secure: true, maxBytes: 64 },
      },
    ]);
    expect(currentToolCards()).toBe(first);
    setToolCards([]);

    const listing = subagentListing({
      running: [
        { id: "s1", state: "running", background: true, startedAt: 10 },
        { id: "", state: "running" },
      ],
      ended: [{ id: "s2", state: "done", parent: "s1", endedAt: 20 }],
      endedOmitted: 2,
      seen: 5,
    });
    expect(listing.running.length).toBe(1);
    expect(listing.running[0]!.id).toBe("s1");
    expect(listing.ended[0]!.parent).toBe("s1");
    expect(listing.endedOmitted).toBe(2);
  });

  test("settings/density customDensities, uniqueID, duplicate, and parseExport", () => {
    const parsed = customDensities([
      null,
      { id: "d1", name: "My Compact", level: 0.25, spacing: 0.9, fontSize: 13, tokens: { tabHeight: 26 } },
    ]);
    expect(parsed.length).toBe(1);
    expect(uniqueID("Cozy", parsed)).toBe("cozy-2");
    expect(uniqueID("!!!", parsed)).toBe("custom");
    const copy = duplicate(PRESETS[1]!, "Compact Copy", parsed);
    expect(copy.basedOn).toBe("compact");
    const imported = parseExport(JSON.stringify({ id: "compact", name: "Imported", level: 0.1 }), parsed);
    expect(imported?.id).toBe("compact-2");
    expect(imported?.basedOn).toBe("compact");
  });

  test("settings/recentWallpapers shelfMiddle, rememberPick, and readRecentWallpapers", () => {
    expect(shelfMiddle(["w1", "w1"], ["w1", "p1", "p2", "p3"], 3)).toEqual(["w1", "p1", "p2"]);
    const base = ["w1", "w2", "w3"];
    // Already visible on shelf -> returns exact array reference.
    expect(rememberPick(base, ["p1"], "w2")).toBe(base);
    // Pushes to front and caps at MAX_REMEMBERED.
    const many = Array.from({ length: MAX_REMEMBERED + 3 }, (_, i) => `pic-${i}`);
    const updated = rememberPick(many, ["p1"], "new-pic");
    expect(updated.length).toBe(MAX_REMEMBERED);
    expect(updated[0]).toBe("new-pic");

    window.localStorage.setItem(RECENT_WALLPAPERS_STORAGE_KEY, JSON.stringify(["none", "folder:x", ...many]));
    const loaded = readRecentWallpapers();
    expect(loaded.length).toBe(MAX_REMEMBERED);
    expect(loaded[0]).toBe("pic-0");
  });

  test("layout/boxSample insetCrop & shownBox clipping cache", () => {
    expect(insetCrop("inset(10px 20px round 8px)")).toEqual([10, 20, 10, 20]);
    expect(insetCrop("inset(-5px 4px 6px 2px)")).toEqual([0, 4, 6, 2]);
    expect(insetCrop("circle(50%)")).toBeNull();

    const parent = document.createElement("div");
    parent.style.overflowY = "hidden";
    parent.getBoundingClientRect = () => ({
      x: 0,
      y: 10,
      width: 100,
      height: 50,
      top: 10,
      left: 0,
      right: 100,
      bottom: 60,
      toJSON: () => ({}),
    });
    const child = document.createElement("div");
    child.style.clipPath = "inset(5px 0px 0px 0px)";
    parent.appendChild(child);
    document.body.appendChild(parent);
    cleanups.push(() => parent.remove());

    const clips = new Map<Element, { x: number; y: number; width: number; height: number } | null>();
    const res = shownBox(child, { x: 0, y: 0, width: 100, height: 100 }, window, true, clips);
    expect(clips.has(parent)).toBe(true);
    expect(res.shown).toEqual({ x: 0, y: 10, width: 100, height: 50 });
  });
});
