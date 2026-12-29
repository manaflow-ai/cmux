import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { playRoomGiven, useListTailRoom } from "../src/agent-session/acpmux/list/useListTailRoom";
import { MotionTrack } from "../src/apps/scene/useSceneMotion";
import { createFilesPanelMotion } from "../src/files-panel-motion";
import { MOTION_MS } from "../src/motion/scale.generated";
import { useSyncListMotion } from "../src/motion/useSyncListMotion";
import { teardownDom } from "./support/domTeardown";

type FakeAnimation = {
  cancelled: boolean;
  playState: "running" | "finished" | "idle";
  startTime: number | null;
  finished: Promise<void>;
  resolveFinished: () => void;
  onfinish: null | (() => void);
  oncancel: null | (() => void);
  addEventListener: (type: string, fn: () => void) => void;
  removeEventListener: (type: string, fn: () => void) => void;
  cancel: () => void;
};

function makeFakeAnimation(): FakeAnimation {
  const listeners = new Map<string, Set<() => void>>();
  let resolveFinished!: () => void;
  const finished = new Promise<void>((resolve) => {
    resolveFinished = resolve;
  });
  const anim: FakeAnimation = {
    cancelled: false,
    playState: "running",
    startTime: null,
    finished,
    resolveFinished,
    onfinish: null,
    oncancel: null,
    addEventListener(type, fn) {
      let set = listeners.get(type);
      if (!set) {
        set = new Set();
        listeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    cancel() {
      if (anim.cancelled) return;
      anim.cancelled = true;
      anim.playState = "idle";
      anim.oncancel?.();
      for (const fn of Array.from(listeners.get("cancel") ?? [])) fn();
      resolveFinished();
    },
  };
  return anim;
}

describe("Wave 55: hidden-tab WAAPI & layout-read guards in useSyncListMotion, files-panel-motion, useSceneMotion, useListTailRoom", () => {
  let dom: JSDOM;
  let saved: [string, boolean, unknown][];
  let root: Root | undefined;
  let hiddenState: boolean;

  function setHidden(hidden: boolean) {
    hiddenState = hidden;
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  }

  beforeEach(() => {
    hiddenState = false;
    dom = new JSDOM("<!doctype html><html><body><div id='app'></div></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window as unknown as Window & typeof globalThis;
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => (hiddenState ? "hidden" : "visible"),
    });
    const scope = globalThis as Record<string, unknown>;
    const globals: Record<string, unknown> = {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      Element: win.Element,
      MutationObserver: win.MutationObserver,
      getComputedStyle: win.getComputedStyle.bind(win),
      Event: win.Event,
      matchMedia: () => ({ matches: false }),
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]]);
    Object.assign(scope, globals);
  });

  afterEach(async () => {
    if (root) {
      await act(async () => {
        root!.unmount();
      });
      root = undefined;
    }
    await teardownDom(saved, { window: dom.window as unknown as Window & typeof globalThis });
  });

  test("useSyncListMotion skips hidden layout reads/animations and cancels active FLIP + exits on page hide", async () => {
    const animations: FakeAnimation[] = [];
    let rectReads = 0;

    const proto = dom.window.HTMLElement.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };

    const rowTops: Record<string, number> = { a: 0, b: 40, c: 80 };
    proto.getBoundingClientRect = function (this: HTMLElement) {
      rectReads += 1;
      const id = this.dataset.syncId;
      if (id) {
        const top = rowTops[id] ?? 0;
        return {
          left: 0,
          top,
          width: 200,
          height: 36,
          right: 200,
          bottom: top + 36,
          x: 0,
          y: top,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return {
        left: 0,
        top: 0,
        width: 200,
        height: 400,
        right: 200,
        bottom: 400,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    type Row = { id: string; title: string };
    function SyncList({ rows }: { rows: Row[] }) {
      const listRef = useRef<HTMLUListElement>(null);
      const motion = useSyncListMotion(listRef, rows);
      return (
        <ul ref={listRef} data-sync-list="">
          {motion.items.map(({ key, row, exiting }) => (
            <li key={key} data-sync-id={row.id} data-sync-exiting={exiting ? "true" : undefined}>
              {row.title}
            </li>
          ))}
        </ul>
      );
    }

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    // 1. Hidden mount & hidden reorder: zero rect reads, zero animations.
    setHidden(true);
    await act(async () => {
      root!.render(
        <SyncList
          rows={[
            { id: "a", title: "A" },
            { id: "b", title: "B" },
          ]}
        />,
      );
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    await act(async () => {
      root!.render(
        <SyncList
          rows={[
            { id: "b", title: "B" },
            { id: "a", title: "A" },
          ]}
        />,
      );
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    // 2. Visible baseline + removal triggers FLIP slide + exiting fade; hide cancels all & drops exiting node.
    setHidden(false);
    rowTops.a = 0;
    rowTops.b = 40;
    rowTops.c = 80;
    await act(async () => {
      root!.render(
        <SyncList
          rows={[
            { id: "a", title: "A" },
            { id: "b", title: "B" },
            { id: "c", title: "C" },
          ]}
        />,
      );
    });
    expect(animations).toHaveLength(0);

    rowTops.b = 0;
    rowTops.c = 40;
    await act(async () => {
      root!.render(
        <SyncList
          rows={[
            { id: "b", title: "B" },
            { id: "c", title: "C" },
          ]}
        />,
      );
    });
    expect(animations.length).toBeGreaterThanOrEqual(2);
    expect(host.querySelector('[data-sync-exiting="true"]')).not.toBeNull();

    await act(async () => {
      setHidden(true);
    });
    expect(animations.every((a) => a.cancelled)).toBe(true);
    expect(host.querySelector('[data-sync-exiting="true"]')).toBeNull();

    // 3. Re-render identical rows while hidden, then wake and re-render the same rows to rebuild baseline,
    // and verify the next visible mutation animates normally (not skipped as initial).
    const sameRows: Row[] = [
      { id: "b", title: "B" },
      { id: "c", title: "C" },
    ];
    await act(async () => {
      root!.render(<SyncList rows={sameRows} />);
    });
    const countBeforeWake = animations.length;
    setHidden(false);
    await act(async () => {
      root!.render(<SyncList rows={sameRows} />);
    });
    expect(animations.length).toBe(countBeforeWake); // baseline rebuilt without spurious fade-in

    rowTops.c = 0;
    rowTops.b = 40;
    await act(async () => {
      root!.render(
        <SyncList
          rows={[
            { id: "c", title: "C" },
            { id: "b", title: "B" },
          ]}
        />,
      );
    });
    expect(animations.length).toBeGreaterThan(countBeforeWake);
  });

  test("createFilesPanelMotion skips hidden layout reads/slides and settles mid-slide on page hide", () => {
    const doc = dom.window.document;
    const panel = doc.createElement("aside");
    const curtain = doc.createElement("div");
    doc.body.append(panel, curtain);

    let rectReads = 0;
    let offsetReads = 0;
    const animations: FakeAnimation[] = [];
    const frames: (() => void)[] = [];

    panel.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        left: 0,
        top: 0,
        width: 280,
        height: 600,
        right: 280,
        bottom: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    panel.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };
    curtain.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };

    const motion = createFilesPanelMotion({
      panel: () => panel,
      curtain: () => curtain,
      body: doc.body,
      currentOffset: () => {
        offsetReads += 1;
        return 120;
      },
      requestFrame: (cb) => frames.push(cb),
      reducedMotion: () => false,
    });

    // Boot (first call): zero rect reads, zero animations.
    motion.set(false);
    expect(rectReads).toBe(0);
    expect(doc.body.dataset.filesHidden).toBe("true");

    // 1. Toggle while hidden: zero rect reads, zero animations, immediate resting state.
    setHidden(true);
    motion.set(true);
    expect(rectReads).toBe(0);
    expect(offsetReads).toBe(0);
    expect(animations).toHaveLength(0);
    expect(doc.body.dataset.filesHidden).toBe("false");
    expect(panel.dataset.filesMotion).toBeUndefined();

    // 2. Visible toggle starts slide + curtain + rAF; mid-slide page hide cancels animations,
    // settles resting dataset, clears motion markers, and invalidates queued rAFs.
    setHidden(false);
    motion.set(false);
    expect(animations.length).toBe(2); // panel slide + curtain slide
    expect(panel.dataset.filesMotion).toBe("running");
    expect(doc.body.dataset.filesHidden).toBe("false"); // waiting on double-rAF

    setHidden(true);
    expect(animations.every((a) => a.cancelled)).toBe(true);
    expect(doc.body.dataset.filesHidden).toBe("true");
    expect(panel.dataset.filesMotion).toBeUndefined();
    expect(panel.dataset.filesMotionTarget).toBeUndefined();

    // Flushing previously queued frames after hide-cancel must be a no-op (no new curtain animations).
    while (frames.length > 0) frames.shift()!();
    expect(animations.length).toBe(2);
  });

  test("MotionTrack skips hidden getComputedStyle/animations and cancels active scene motion on page hide", () => {
    const doc = dom.window.document;
    const node = doc.createElement("div");
    node.style.opacity = "0.2";
    doc.body.appendChild(node);

    const animations: FakeAnimation[] = [];
    node.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };

    const origGcs = dom.window.getComputedStyle.bind(dom.window);
    let gcsCalls = 0;
    dom.window.getComputedStyle = ((el: Element, pseudo?: string | null) => {
      gcsCalls += 1;
      return origGcs(el, pseudo);
    }) as typeof dom.window.getComputedStyle;

    const track = new MotionTrack();
    const timing = { duration: MOTION_MS.standard, easing: "ease-out" };

    // 1. Hidden updates perform zero getComputedStyle calls and launch zero animations.
    setHidden(true);
    track.update(node, ["opacity"], timing, ["opacity"]);
    node.style.opacity = "1";
    track.update(node, ["opacity"], timing, ["opacity"]);
    expect(gcsCalls).toBe(0);
    expect(animations).toHaveLength(0);

    // 2. Visible baseline + prop change starts WAAPI animation; mid-flight page hide cancels it immediately.
    setHidden(false);
    node.style.opacity = "0.2";
    track.update(node, ["opacity"], timing, ["opacity"]);
    expect(animations).toHaveLength(0);

    node.style.opacity = "1";
    track.update(node, ["opacity"], timing, ["opacity"]);
    expect(animations).toHaveLength(1);
    expect(animations[0]!.cancelled).toBe(false);

    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);
  });

  test("useListTailRoom / playRoomGiven skips hidden drops and cancels active animations on page hide & unmount", async () => {
    const doc = dom.window.document;
    const thread = doc.createElement("div");
    doc.body.appendChild(thread);
    const animations: FakeAnimation[] = [];
    thread.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim as unknown as Animation;
    };

    // 1. Hidden drop launches zero animations.
    setHidden(true);
    expect(playRoomGiven(thread, 40)).toBeUndefined();
    expect(animations).toHaveLength(0);

    // 2. Visible drop launches animation; page hide cancels it immediately.
    setHidden(false);
    const anim = playRoomGiven(thread, 40);
    expect(anim).toBeDefined();
    expect(animations).toHaveLength(1);
    setHidden(true);
    expect(animations[0]!.cancelled).toBe(true);

    // 3. Hook cancels in-flight animation on unmount too.
    setHidden(false);
    let fireDrop!: (n: number) => void;
    const engine = {
      watchRoom(listener: (dropped: number) => void) {
        fireDrop = listener;
        return () => {};
      },
    };
    function Harness() {
      const ref = useRef<HTMLDivElement | null>(thread);
      useListTailRoom(engine, ref);
      return null;
    }
    const host = doc.getElementById("app")!;
    root = createRoot(host);
    await act(async () => {
      root!.render(<Harness />);
    });
    fireDrop(32);
    expect(animations).toHaveLength(2);
    expect(animations[1]!.cancelled).toBe(false);

    await act(async () => {
      root!.unmount();
    });
    root = undefined;
    expect(animations[1]!.cancelled).toBe(true);
  });
});
