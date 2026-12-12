// Older history pages in once per loaded page while the reader is near the top. Streaming
// commits, resizes and follow-scroll re-render the transcript many times a second; none of them
// may ask for the same page again (#21369, silently undone by a stale-base squash in #21194).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { openSettled } from "./support/openSettled";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
// Each element's ResizeObserver callback, which the test fires as a redrawn row would.
const observers = new Map<Element, (entries: { target: Element }[]) => void>();
// The elements observed since a test last cleared this: a page delivers a new observation in the frame
// it was made in, after the frame's callbacks and before its paint.
const observedAnew = new Set<Element>();
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    constructor(private readonly callback: (entries: { target: Element }[]) => void) {}
    observe(target: Element) {
      observers.set(target, this.callback);
      observedAnew.add(target);
    }
    unobserve(target: Element) {
      observers.delete(target);
    }
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, value);
  },
});
// jsdom has no layout: each row draws at a height of its own, which a redraw can change.
const drawnHeights = new Map<string, number>();
const drawnHeight = (id: string) => drawnHeights.get(id) ?? 40 + (id.length % 7) * 9;
dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
  const height = this.dataset.rowId ? drawnHeight(this.dataset.rowId) : 0;
  return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: height, width: 0, height, toJSON() {} } as DOMRect;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
const turn = (index: number) => [
  row(`t${index}-user`, "user", { text: `Question ${index}` }),
  row(`t${index}-answer`, "assistant", { text: `Answer ${index}.` }),
  row(`t${index}-end`, "turnSummary", { status: "completed", durationMs: 1_000 }),
];

test("a streaming reply near the top asks for the older page once, and the next page once more", async () => {
  let history = Array.from({ length: 3 }, (_, index) => turn(index + 10)).flat();
  let reply = row("live-answer", "assistant", { text: "First words", streaming: true });
  const root = createRoot(dom.window.document.getElementById("root")!);
  let asked = 0;
  // Out until its page lands, as the client's read is (direct.ts `loadOlder`): while a page is in flight
  // only the transcript's own bookkeeping can dedupe.
  let land = () => {};
  const onLoadOlder = () => {
    asked += 1;
    return new Promise<void>((resolve) => (land = resolve));
  };
  const draw = async () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView([...history, reply], new Set(), { working: true, now: at })}
          working
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder
          onLoadOlder={onLoadOlder}
          sessionId="s1"
        />,
      ),
    );
  try {
    await draw();
    // A chat's open asks once its newest rows have painted: a frame, then a task.
    await openSettled(dom.window);
    expect(asked).toBe(1);
    for (let step = 1; step <= 6; step += 1) {
      reply = { ...reply, version: reply.version + 1, text: `${reply.text} more ${step}.` };
      await draw();
    }
    expect(asked).toBe(1);
    // The page lands above the first row: the reader is still near the top, so the next page is asked for.
    history = [...turn(9), ...history];
    land();
    await draw();
    expect(asked).toBe(2);
  } finally {
    await act(async () => root.unmount());
  }
});

// On both lists, each by its name: the room above the loaded rows and the thumb's range are the shipped list's
// conversation/olderReserve.ts, which the anchored list runs in list/listOlderRoom.ts.
// `streams` on the anchored list's case: until that list is the default, it draws only a live chat's transcript.
const LIST_FLAG = "cmux.acpmux.anchoredList";
test.each(
  (["shipped", "anchored"] as const).flatMap((list) => [
    [list, true, false] as const,
    [list, false, false] as const,
    [list, true, true] as const,
  ]),
)("a thumb drag keeps its range through pages (%s list), seeded=%s, switching=%s", async (list, seeded, switching) => {
  dom.window.localStorage.setItem(LIST_FLAG, list === "anchored" ? "1" : "0");
  let history = Array.from({ length: 20 }, (_, index) => turn(index + 30)).flat();
  const originalSession = `thumb-history-${list}-${seeded}-${switching}`;
  let session = originalSession;
  const root = createRoot(dom.window.document.getElementById("root")!);
  let asked = 0;
  const load = () => {
    asked += 1;
    return new Promise<void>(() => {});
  };
  const draw = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          rows={history}
          onToggleActivity={() => {}}
          expanded={new Set()}
          canLoadOlder
          promptCount={seeded ? 50 : undefined}
          onLoadOlder={load}
          sessionId={session}
        />,
      ),
    );
  try {
    await draw();
    const node = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const spacer = () => node.querySelector<HTMLElement>(".acpmux-spacer")!;
    const total = () => Number.parseFloat(spacer().style.height);
    Object.defineProperties(node, {
      offsetWidth: { value: 772, configurable: true },
      scrollHeight: { get: total, configurable: true },
    });
    node.getBoundingClientRect = () =>
      ({ left: 0, top: 0, width: 772, height: VIEWPORT, right: 772, bottom: VIEWPORT }) as DOMRect;
    const event = (type: string, y: number, buttons = 1) => {
      const input = new dom.window.MouseEvent(type, { bubbles: true, clientX: 768, clientY: y, buttons });
      Object.defineProperty(input, "pointerType", { value: "mouse" });
      return input;
    };
    const height = total();
    const room = Number(spacer().dataset.olderRoom);
    if (seeded) expect(room).toBeGreaterThan(0);
    await act(async () => node.dispatchEvent(event("pointerdown", 400)));
    const draggedTo = Math.max(0, room - 20);
    await act(async () => {
      dom.window.document.dispatchEvent(event("pointermove", 300));
      node.scrollTop = draggedTo;
      node.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
    });
    expect(node.scrollTop).toBe(draggedTo);
    expect(total()).toBeCloseTo(height, 3);
    expect(asked).toBeGreaterThan(0);

    history = [...Array.from({ length: 5 }, (_, index) => turn(index + 25)).flat(), ...history];
    await draw();
    expect(node.scrollTop).toBe(draggedTo);
    expect(total()).toBeCloseTo(height, 3);
    // A much taller earlier turn can exceed the reserved estimate entirely.
    const tall = turn(24).map((entry) =>
      entry.kind === "assistant" ? { ...entry, text: "Earlier detail.\n".repeat(1000) } : entry,
    );
    for (const entry of tall) drawnHeights.set(entry.id, 12000);
    history = [...tall, ...history];
    await draw();
    expect(total()).toBeCloseTo(height, 3);
    expect(node.scrollTop).toBe(draggedTo);
    if (switching) {
      session = `${originalSession}-other`;
      await draw();
    }
    await act(async () => dom.window.document.dispatchEvent(event("pointerup", 300, 0)));
    session = originalSession;
    await draw();
    expect(total()).toBeGreaterThan(height);
  } finally {
    await act(async () => root.unmount());
    dom.window.localStorage.removeItem(LIST_FLAG);
  }
});

// On both lists, each by its name: a step into the room above the loaded rows is given back, by its scroll
// event and, before that, by the frame guard's read in the frame that paints the step
// (conversation/frameGuard.ts; the anchored list runs it in list/listFrameGuard.ts). The view there showed no
// row (test/transcript-scroll-no-blank.test.ts counts those frames in a browser).
test.each(["shipped", "anchored"] as const)(
  "a scroll into the room above the loaded rows leaves the view on the first loaded row (%s list)",
  async (list) => {
    dom.window.localStorage.setItem(LIST_FLAG, list === "anchored" ? "1" : "0");
    const history = Array.from({ length: 20 }, (_, index) => turn(index + 30)).flat();
    const root = createRoot(dom.window.document.getElementById("root")!);
    let asked = 0;
    const load = () => {
      asked += 1;
      return new Promise<void>(() => {});
    };
    try {
      await act(async () =>
        root.render(
          <VirtualTranscript
            streams={list === "anchored"}
            rows={history}
            onToggleActivity={() => {}}
            expanded={new Set()}
            canLoadOlder
            promptCount={200}
            onLoadOlder={load}
            sessionId={`room-step-${list}`}
          />,
        ),
      );
      await openSettled(dom.window);
      const node = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
      const spacer = node.querySelector<HTMLElement>(".acpmux-spacer")!;
      Object.defineProperty(node, "scrollHeight", {
        get: () => Number.parseFloat(spacer.style.height),
        configurable: true,
      });
      const room = Number(spacer.dataset.olderRoom);
      expect(room).toBeGreaterThan(5 * VIEWPORT);
      const first = () => node.querySelector(`[data-row-id="${history[0]!.id}"]`);
      /// The reader's wheel to `top`: the wheel, the browser's move, and its scroll event a frame later.
      const wheelTo = (top: number, event: boolean) =>
        act(async () => {
          node.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: top - node.scrollTop }));
          node.scrollTop = top;
          if (event) node.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
        });
      // A fling far past the first loaded row.
      await wheelTo(room - 3000, true);
      expect(node.scrollTop).toBe(room);
      expect(first()).not.toBeNull();
      expect(asked).toBeGreaterThan(0);
      // A step from there, which mounts no other row.
      await wheelTo(room - 100, true);
      expect(node.scrollTop).toBe(room);
      // A step a frame callback made: its scroll event is a frame away. The guard observes an element
      // anew, so the page delivers its read after the frame's callbacks and before its paint: the step
      // is given back in the frame that would have painted the room. The shipped list's guard observes
      // the scroller with an observer of its own; the anchored list's observes the spacer with the
      // rows' observer, so its read comes before the rows' reports in every browser (listFrameGuard.ts).
      const watched = list === "anchored" ? spacer : node;
      observedAnew.clear();
      await wheelTo(room - 400, false);
      expect(node.scrollTop).toBe(room - 400);
      expect(observedAnew.has(watched)).toBe(true);
      await act(async () => observers.get(watched)?.([{ target: watched }]));
      expect(node.scrollTop).toBe(room);
      expect(first()).not.toBeNull();
    } finally {
      await act(async () => root.unmount());
      dom.window.localStorage.removeItem(LIST_FLAG);
    }
  },
);
