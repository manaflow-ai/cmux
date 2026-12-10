import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { installJsdomScroller } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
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
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => 600);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { liveStepsBack } = await import("../src/agent-session/acpmux/chatSnapshot/live");
const { fitLiveComposer } = await import("../src/agent-session/acpmux/chatSnapshot/liveComposer");
const { SNAPSHOT_HOST_TAG } = await import("../src/agent-session/acpmux/chatSnapshot/shared");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("remeasureMounted re-measures mounted rows after registry/look changes so tall rows never overlap", async () => {
  const rows: AcpmuxRow[] = Array.from({ length: 12 }, (_, i) => ({
    id: `row-${i}`,
    kind: i % 2 === 0 ? "user" : "assistant",
    text: `Message ${i}`,
    version: 1,
    at: i + 1,
  }));

  // Simulate rows whose real rendered DOM height (180px) exceeds their pure-JS estimate (~44px).
  const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
  dom.window.HTMLElement.prototype.getBoundingClientRect = function () {
    if (this.classList?.contains("acpmux-row")) {
      const top = Number.parseFloat(this.style.top || "0") || 0;
      return {
        x: 0,
        y: top,
        top,
        left: 0,
        right: 720,
        bottom: top + 180,
        width: 720,
        height: 180,
        toJSON: () => ({}),
      } as DOMRect;
    }
    return origRect.call(this);
  };

  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript sessionId="sess-overlap" rows={rows} onToggleActivity={() => {}} expanded={new Set()} />,
      );
    });
    // Trigger `virtualApi.measure()` via a registry object identity change while rows stay mounted.
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="sess-overlap"
          rows={rows}
          registry={{}}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    });

    const mounted = [...dom.window.document.querySelectorAll<HTMLElement>(".acpmux-row")].sort(
      (a, b) => Number(a.dataset.index) - Number(b.dataset.index),
    );
    expect(mounted.length).toBeGreaterThan(2);
    for (let i = 1; i < mounted.length; i += 1) {
      const prevTop = Number.parseFloat(mounted[i - 1]!.style.top || "0");
      const currTop = Number.parseFloat(mounted[i]!.style.top || "0");
      expect(
        currTop,
        `row ${mounted[i]!.dataset.rowId} overlapped ${mounted[i - 1]!.dataset.rowId}`,
      ).toBeGreaterThanOrEqual(prevTop + 180 - 0.5);
    }
  } finally {
    dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    await act(async () => root.unmount());
  }
});

test("liveStepsBack does not hold snapshot when rows are released while hidden, and fitLiveComposer ignores opacity-0 host", () => {
  const doc = dom.window.document;
  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  host.style.opacity = "0";
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = `<div class="acpmux-scroll" data-cmux-shown-scroller="true"><div class="acpmux-row">old</div></div><div class="acpmux-composer-box"><textarea></textarea></div>`;
  doc.body.appendChild(host);

  const rootEl = doc.getElementById("root")!;
  rootEl.innerHTML = `<div class="acpmux-scroll" data-cmux-shown-scroller="true" data-rows-released="true"></div><div class="acpmux-composer-box"><textarea></textarea></div>`;

  try {
    expect(liveStepsBack(doc)).toBe(false);
    expect(fitLiveComposer(doc)).toBe(false);
  } finally {
    host.remove();
    rootEl.innerHTML = "";
  }
});
