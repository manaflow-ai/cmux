// l10n-allow-file: test fixtures.
// Verifies cold New Tab ComposerPickers hydrates permissions and reasoning effort synchronously on
// frame 0 from Swift-seeded startDefaults (zero waiting on `_acpmux/start_mode` or `_acpmux/harnesses`)
// and keeps bootChromeCache warm so subsequent `#nt-boot` paints match hydrated NewTabScreen 1:1.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
const added: string[] = [];
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(dom.window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: dom.window.Node,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  (await import("../src/agent-session/acpmux/newChatMode")).resetNewChatModesForTests();
  (await import("../src/agent-session/acpmux/startDefaults")).resetStartDefaultsForTests();
  const { setStartModeSource, resetStartModesForTests } = await import("../src/agent-session/acpmux/startMode");
  setStartModeSource(undefined);
  resetStartModesForTests();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const key of added) delete scope[key];
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;

test("cold New Tab ComposerPickers hydrates Ask for approval + High synchronously before daemon RPCs arrive, with zero change when RPCs resolve", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { OnNewTab } = await import("../src/agent-session/acpmux/newTabComposer");
  const { newTabHost } = await import("../src/agent-session/acpmux/newTabModel");
  const { setStartModeSource } = await import("../src/agent-session/acpmux/startMode");
  const { readBootChromeCache } = await import("../src/agent-session/acpmux/newtab/bootChromeCache");

  let resolveStartMode!: (value: { modeId: string; name?: string } | undefined) => void;
  setStartModeSource(
    () =>
      new Promise((resolve) => {
        resolveStartMode = resolve;
      }),
  );

  // Seed Swift Settings defaults as `window.__cmuxNewTabContext` delivers them at document start.
  newTabHost({
    newTab: {
      kind: "agent",
      startDefaults: {
        permissionMode: "ask",
        efforts: { codex: "high" },
      },
    },
  });

  const coldSnapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog: [],
    summary: {
      sessionId: "",
      turnCount: 0,
      harness: "codex",
      model: "gpt-6.3-astra",
      cwd: "/Users/dev/Projects",
    },
  } as unknown as Snapshot;

  const queryClient = new QueryClient();
  const renderPickers = (snapshot: Snapshot) => (
    <QueryClientProvider client={queryClient}>
      <OnNewTab value={true}>
        <ComposerPickers
          snapshot={snapshot}
          startsChat
          cwd="/Users/dev/Projects"
          onModel={() => {}}
          onMode={() => {}}
          onEffort={() => {}}
        />
      </OnNewTab>
    </QueryClientProvider>
  );

  act(() => {
    root = createRoot(host);
    root.render(renderPickers(coldSnapshot));
  });

  // Frame 0 (before _acpmux/start_mode or _acpmux/harnesses has answered): exact settings are already painted.
  const accessBefore = host.querySelector(".acpmux-access-trigger")?.textContent?.trim();
  const iconBefore = host.querySelector(".acpmux-access-trigger svg")?.getAttribute("data-mode-icon");
  const effortBefore = host.querySelector(".acpmux-model-detail")?.textContent?.trim();
  expect(accessBefore).toBe("Ask for approval");
  expect(iconBefore).toBe("hand");
  expect(effortBefore).toBe("High");

  // bootChromeCache has already recorded the rendered chips for the next cold boot.
  const cached = readBootChromeCache(dom.window as unknown as Window);
  expect(cached.accessChips?.["codex\u0000/Users/dev/Projects"]?.label).toBe("Ask for approval");
  expect(cached.accessChips?.["codex\u0000/Users/dev/Projects"]?.icon).toBe("hand");
  expect(cached.effortChips?.codex).toEqual({ id: "high", label: "High" });

  // Now simulate async `_acpmux/start_mode` + `_acpmux/harnesses` resolving later with the same settings:
  // rendered text and icons must stay 100% unchanged (zero layout shift).
  const hydratedSnapshot = {
    ...coldSnapshot,
    catalog: [
      {
        id: "codex",
        name: "Codex",
        family: "codex",
        reportsModes: true,
        start: { model: "gpt-6.3-astra", effort: "high" },
        models: [
          {
            id: "gpt-6.3-astra",
            name: "GPT-6.3-Astra",
            shortName: "GPT-6.3-Astra",
            defaultEffort: "medium",
            efforts: ["low", "medium", "high"],
          },
        ],
      },
    ],
  } as unknown as Snapshot;

  await act(async () => {
    resolveStartMode({ modeId: "agent", name: "Agent" });
    await Promise.resolve();
    root!.render(renderPickers(hydratedSnapshot));
  });

  expect(host.querySelector(".acpmux-access-trigger")?.textContent?.trim()).toBe(accessBefore);
  expect(host.querySelector(".acpmux-access-trigger svg")?.getAttribute("data-mode-icon")).toBe(iconBefore);
  expect(host.querySelector(".acpmux-model-detail")?.textContent?.trim()).toBe(effortBefore);
});
