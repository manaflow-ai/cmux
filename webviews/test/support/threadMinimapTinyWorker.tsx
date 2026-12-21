// Worker/shared runner for test/thread-minimap-tiny.test.tsx: verifies every prompt count and
// scroll offset for a slice of pane heights inside an isolated JSDOM instance.
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../../src/agent-session/acpmux/model";
import type { IndexedEntry, IndexedResult } from "./boundedWorkers";
import { teardownDom, trackReactScheduler } from "./domTeardown";
import { manualRailFrames } from "./manualRailFrames";
import { railFrame } from "./railFrame";

export const TINY_MINIMAP_HEIGHTS = Array.from({ length: 16 }, (_, index) => 96 + index * 16);
const PROMPT_COUNTS = [4, 5, 6, 8, 12, 20, 40, 70] as const;
/// The 2.5rem fade the list draws at an edge, unless the rail sets a shorter one.
const LIST_FADE = 40;

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const chat = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    row(`user-${index + 1}`, "user", `Question ${index}`),
    row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
    { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

export async function runTinyMinimapHeights(heights: readonly number[]): Promise<string[][]> {
  (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = {
    "thread-minimap-layout": "compact",
  };

  const dom = new JSDOM("<!doctype html><div id=root></div>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const elementProto = dom.window.Element.prototype as unknown as { getAnimations?: () => unknown[] };
  elementProto.getAnimations ??= () => [];
  const runFrame = manualRailFrames(dom.window);
  const realNow = performance.now.bind(performance);
  let readerClock = 0;
  performance.now = () => realNow() + readerClock;

  function drawFrame() {
    readerClock += 1000 / 60;
    runFrame(performance.now());
  }

  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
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
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
    innerHeight: 900,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);

  try {
    const { turnView } = await import("../../src/agent-session/acpmux/conversation/turns");
    Object.defineProperty(dom.window, "innerHeight", { configurable: true, value: 900 });

    let viewport = 600;
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get: () => viewport,
    });
    Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get: () => 1040,
    });
    const offsets = new WeakMap<object, number>();
    const railPitch = (list: HTMLElement) => Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-pitch"));
    const listRoom = (node: HTMLElement) => {
      const pitch = railPitch(node);
      return Math.max(
        0,
        [...node.children].reduce(
          (sum, child) =>
            sum +
            (child.querySelector("[data-tick]") ? pitch : Number.parseFloat((child as HTMLElement).style.height) || 0),
          0,
        ) - Number.parseFloat(node.parentElement?.style.height ?? "0"),
      );
    };
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
      configurable: true,
      get(this: object) {
        return offsets.get(this) ?? 0;
      },
      set(this: HTMLElement, value: number) {
        offsets.set(
          this,
          this.classList.contains("acpmux-minimap__list") ? Math.max(0, Math.min(listRoom(this), value)) : value,
        );
      },
    });

    const { act } = await import("react");
    const { createRoot } = await import("react-dom/client");
    const { VirtualTranscript } = await import("../../src/agent-session/acpmux/App");

    const rowsByCount = new Map(PROMPT_COUNTS.map((count) => [count, turnView(chat(count), new Set())]));
    const document = dom.window.document;
    const results: string[][] = [];

    for (const height of heights) {
      viewport = height;
      const clipped: string[] = [];
      for (const count of PROMPT_COUNTS) {
        const host = document.createElement("div");
        document.body.append(host);
        const root = createRoot(host);
        try {
          await act(async () =>
            root.render(
              <VirtualTranscript
                rows={rowsByCount.get(count)!}
                sessionId={`tiny-${height}-${count}`}
                onToggleActivity={() => {}}
                expanded={new Set()}
              />,
            ),
          );
          await railFrame();
          const scroller = host.querySelector<HTMLElement>(".acpmux-scroll")!;
          const end = scroller.scrollTop;
          const stride = Math.max(7, Math.ceil(end / 120));
          const offsetsList = [
            ...Array.from({ length: Math.floor(end / stride) + 1 }, (_, step) => step * stride),
            end - 1,
            end,
          ];
          for (const at of offsetsList.filter((at) => at >= 0)) {
            readerClock += 200;
            scroller.scrollTop = at;
            await act(async () => {
              scroller.dispatchEvent(new dom.window.Event("scroll"));
              // The rail places its band in the frame after a scroll event, and its list in the frame after
              // that, as a browser runs them (ThreadMinimap.tsx `scrolled`, `place`).
              for (let frames = 0; frames < 4; frames++) {
                drawFrame();
                await Promise.resolve();
              }
            });
            const rail = host.querySelector<HTMLElement>(".acpmux-minimap__rail");
            if (!rail) {
              clipped.push(`${count} prompts at ${at} px: no rail`);
              break;
            }
            const list = host.querySelector<HTMLElement>(".acpmux-minimap__list")!;
            const pitch = railPitch(list);
            const railHeight = Number.parseFloat(rail.style.height);
            const railTop = Number.parseFloat(rail.style.top);
            const fade = Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-fade")) || LIST_FADE;
            const lit = [...list.querySelectorAll<HTMLElement>('[data-tick][aria-current="true"]')].map((tick) =>
              Number(tick.dataset.tick),
            );
            // Prompts whose rows could not all be on screen together are not a band the rail can owe.
            if (lit.length * pitch > viewport) continue;
            const from = list.hasAttribute("data-fade-top") ? fade : 0;
            const to = railHeight - (list.hasAttribute("data-fade-bottom") ? fade : 0);
            // The transcript's faded edges, where the pane has room for the rail clear of them.
            const roomy = railHeight <= viewport - 24 - 18 - 8;
            const maskFrom = scroller.hasAttribute("data-fade-top") ? 24 : 0;
            const maskTo = viewport - (scroller.hasAttribute("data-fade-bottom") ? 18 : 0);
            for (const index of lit) {
              const y = index * pitch - list.scrollTop;
              if (y < from || y + pitch > to)
                clipped.push(
                  `${count} prompts at ${at} px: tick ${index} at ${y}..${y + pitch} of ${from}..${to} in ${railHeight} px`,
                );
              else if (roomy && (railTop + y < maskFrom || railTop + y + pitch > maskTo))
                clipped.push(
                  `${count} prompts at ${at} px: tick ${index} at ${railTop + y} px, under the transcript's fade`,
                );
            }
            if (clipped.length > 10) break;
          }
        } finally {
          await act(async () => root.unmount());
          host.remove();
        }
        if (clipped.length > 10) break;
      }
      viewport = 600;
      results.push(clipped);
    }
    return results;
  } finally {
    performance.now = realNow;
    await teardownDom(saved, { window: dom.window, scope });
    delete (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments;
  }
}

if (!isMainThread && parentPort) {
  trackReactScheduler();
  const { entries } = workerData as { entries: Array<IndexedEntry<number>> };
  const results = await runTinyMinimapHeights(entries.map((entry) => entry.item));
  const payload: Array<IndexedResult<string[]>> = entries.map((entry, idx) => ({
    index: entry.index,
    result: results[idx]!,
  }));
  parentPort.postMessage(payload);
}
