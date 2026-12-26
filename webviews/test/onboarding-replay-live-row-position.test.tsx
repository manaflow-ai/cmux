// Regression test for immersive onboarding replay live tool-call positioning:
// Since #82762, TanStackTranscript places `#acpmux-row-thinking-live` with `top: 0` and inline
// `transform: translateY(placedTop)`. Any injected onboarding CSS that animates or sets `transform`
// or `scale` on a transcript row article (or holds a finished `both`/`forwards` fill-mode) can
// override `RowFrame` inline `transform` and teleport running tool calls ("Run component and
// contrast tests") up to y=0 beside the user bubble above "Working for 2s >".
import { afterAll, afterEach, expect, test } from "bun:test";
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
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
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

const viewportHeight = 600;
const viewportWidth = 760;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", {
  configurable: true,
  get: () => viewportWidth,
});
installJsdomScroller(dom.window as never, () => viewportHeight);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { startOnboardingReplay } = await import("../src/agent-session/acpmux/onboardingReplay");

function parseRowVisualY(el: HTMLElement): number {
  const top = Number.parseFloat(el.style.top || "0");
  const marginTop = Number.parseFloat(el.style.marginTop || "0");
  const match = /translateY\((-?\d+(?:\.\d+)?)px\)/.exec(el.style.transform || "");
  const translateY = match ? Number.parseFloat(match[1]!) : 0;
  return top + marginTop + translateY;
}

function selectorTargetsRowArticle(rawSelector: string): boolean {
  return rawSelector.split(",").some((part) => {
    const tokens = part.trim().split(/\s+/);
    const subject = tokens.at(-1) ?? "";
    return /(#acpmux-row-|\.acpmux-row\b|\.acpmux-thinking\b|\.cv-worked\b)/.test(subject);
  });
}

afterEach(() => {
  startOnboardingReplay(() => {}, "webapp-blank");
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("onboardingReplay injected CSS never overrides transform/scale on row articles or holds fill-mode", () => {
  startOnboardingReplay(() => {}, "webapp-scrub");
  const styleEl = dom.window.document.getElementById("cmux-onboarding-demo-style");
  expect(styleEl).not.toBeNull();
  const css = styleEl!.textContent ?? "";

  // 1. No @keyframes block in onboardingReplay CSS may animate `transform` or `scale`.
  for (const match of css.matchAll(/@keyframes\s+[\w-]+\s*\{([\s\S]*?\}\s*)\}/g)) {
    const keyframesBody = match[1]!;
    expect(keyframesBody).not.toMatch(/\btransform\s*:/);
    expect(keyframesBody).not.toMatch(/\bscale\s*[:(]/);
  }

  // 2. No animation declaration may hold `both` or `forwards` fill-mode past completion.
  for (const match of css.matchAll(/\banimation\s*:[^;]*;/g)) {
    expect(match[0]).not.toMatch(/\b(both|forwards)\b/);
  }

  // 3. No rule whose subject is a transcript row article may declare `transform` or `scale`
  //    (descendant elements like `.cv-user__bubble` remain free to animate).
  const stripped = css.replace(/\/\*[\s\S]*?\*\//g, "").replace(/@keyframes\s+[\w-]+\s*\{[\s\S]*?\}\s*\}/g, "");
  for (const match of stripped.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    const selector = match[1]!.trim();
    const body = match[2]!;
    if (selectorTargetsRowArticle(selector)) {
      expect(body).not.toMatch(/\btransform\b/);
      expect(body).not.toMatch(/\bscale\b/);
    }
  }
});

test("onboarding live tool call row stays placed beneath Working for and the user bubble", async () => {
  let latestRows: AcpmuxRow[] = [];
  let latestWorking = false;
  startOnboardingReplay((rows, fields) => {
    latestRows = rows;
    latestWorking = fields?.isWorking ?? false;
  }, "webapp-scrub");

  const scrub = (dom.window as unknown as { __cmuxOnbScrubBeat1?: (ms: number) => boolean }).__cmuxOnbScrubBeat1;
  expect(typeof scrub).toBe("function");
  scrub!(1100);
  expect(latestWorking).toBe(true);

  // Test the exact in-flight test step ("Run component and contrast tests") from Beat 1.
  const at = Date.now() - 2580;
  const userRow = latestRows.find((r) => r.id === "onb-web-user")!;
  expect(userRow).toBeDefined();
  const runningTestRows: AcpmuxRow[] = [
    { ...userRow, at },
    {
      id: "onb-web-act",
      version: 9,
      at: at + 280,
      kind: "activity",
      toolCount: 4,
      streaming: true,
      items: [
        {
          kind: "tool",
          text: "bun test",
          tool: {
            id: "onb-web-t4",
            title: "bun test",
            description: "Run component and contrast tests",
            kind: "execute",
            status: "in_progress",
            startedAt: at + 2280,
            command: "bun test",
          },
        },
      ],
    },
  ];
  const shaped = turnView(runningTestRows, new Set(), { working: true, now: at + 2580 });

  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          streams
          working
          sessionId="onboarding-live-position"
          rows={shaped}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );

    const userEl = dom.window.document.getElementById("acpmux-row-onb-web-user");
    const workingEl = dom.window.document.querySelector<HTMLElement>('[data-row-id="worked-onb-web-user"]');
    const liveEl = dom.window.document.getElementById("acpmux-row-thinking-live");

    expect(userEl).not.toBeNull();
    expect(workingEl).not.toBeNull();
    expect(liveEl).not.toBeNull();
    expect(liveEl!.textContent).toContain("Run component and contrast tests");

    // `#acpmux-row-thinking-live` is positioned via compositedTop (`top: 0px; transform: translateY(Ypx)`).
    expect(liveEl!.style.top).toBe("0px");
    expect(liveEl!.style.transform).toMatch(/^translateY\(\d+(?:\.\d+)?px\)$/);

    const userY = parseRowVisualY(userEl!);
    const workingY = parseRowVisualY(workingEl!);
    const liveY = parseRowVisualY(liveEl!);

    expect(workingY).toBeGreaterThan(userY);
    expect(liveY).toBeGreaterThan(workingY);
  } finally {
    await act(async () => root.unmount());
  }
});
