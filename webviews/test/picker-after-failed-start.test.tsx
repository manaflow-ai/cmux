// l10n-allow-file: test fixtures.
// A pick after a failed start draws the pick on every surface (coordinator's Leo Int run, 2026-12-08:
// Claude -> Codex, which failed to start, -> Antigravity's Gemini 4 Neon: the picker checked Gemini 4 Neon,
// the composer's model chip still read GPT-6.2 Sol). Leo: "often we're not reflecting the state? ... i only
// expect changes to be atomic."
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { SwitchPort } from "../src/agent-session/acpmux/harnessSwitch";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;

const catalog = [
  { id: "claude", name: "Claude Code", family: "claude", models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }] },
  {
    id: "codex",
    name: "Codex",
    family: "codex",
    models: [
      { id: "gpt-6-2-sol", name: "GPT-6.2 Sol" },
      { id: "gpt-6-2-astra", name: "GPT-6.2 Astra" },
    ],
  },
  {
    id: "antigravity",
    name: "Antigravity",
    family: "antigravity",
    models: [
      { id: "gemini-4-neon", name: "Gemini 4 Neon" },
      { id: "gemini-3-8-flash", name: "Gemini 3.8 Flash" },
    ],
  },
] as unknown as Snapshot["catalog"];

function raw(sessionId: string | undefined, harness = "claude", model = "claude-opus-5-5"): Snapshot {
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: sessionId ? [{ sessionId, harness, turnCount: 0 }] : [],
    connection: "connected",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    ...(sessionId ? { sessionId, summary: { sessionId, harness, model, turnCount: 0, cwd: "/w" } } : {}),
  } as unknown as Snapshot;
}

async function render(snapshot: Snapshot) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  function Host() {
    const picker = usePickerCatalog(snapshot.catalog, {});
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        showPlan={false}
      />
    );
  }
  root ??= createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
      </QueryClientProvider>,
    );
  });
}

const chip = () => {
  const button = host.querySelector<HTMLElement>('[data-menu="Model"]');
  return `${button?.getAttribute("title") ?? ""} | ${button?.textContent ?? ""}`;
};

test("a pick after a failed start names the pick on the model chip", async () => {
  const { HarnessSwitch, applySwitch } = await import("../src/agent-session/acpmux/harnessSwitch");
  let shown: string | undefined = "a";
  let shownHarness = "claude";
  let shownModel = "claude-opus-5-5";
  let release: (() => void) | undefined;
  const port = {
    turnRunning: () => false,
    shown: () => (shown ? { sessionId: shown, harness: shownHarness, empty: true, cwd: "/w" } : undefined),
    create: async (harness: string) => {
      if (harness === "codex")
        throw Object.assign(new Error("This folder is outside the folders this pane may use"), {
          data: { code: "transport.path_outside_roots" },
        });
      await new Promise<void>((done) => (release = done));
      return "g1";
    },
    leave: () => {
      shown = undefined;
    },
    open: async (sessionId: string) => {
      shown = sessionId;
      shownHarness = "antigravity";
      shownModel = "gemini-4-neon";
      return sessionId;
    },
    attached: async () => true,
    send: async () => undefined,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  } as unknown as SwitchPort;
  const store = new HarnessSwitch();
  store.connect(port);
  const drawn = () => {
    const client = raw(shown, shownHarness, shownModel);
    store.reconcile(client);
    return applySwitch(client, store.view(), client.catalog);
  };
  const seen: string[] = [];
  const look = async (label: string) => {
    const snap = drawn();
    await render(snap);
    seen.push(
      `${label}: summary ${snap.summary?.harness}/${snap.summary?.model} switching ${snap.switching?.harness}/${snap.switching?.phase} chip ${chip()}`,
    );
  };
  await look("claude");
  await store.switchTo("codex", "/outside", { model: "gpt-6-2-sol" }).catch(() => undefined);
  await new Promise((done) => setTimeout(done, 5));
  await look("codex failed");
  const started = store.switchTo("antigravity", undefined, { model: "gemini-4-neon" });
  await look("antigravity starting");
  await new Promise((done) => setTimeout(done, 5));
  release?.();
  await started.catch(() => undefined);
  await new Promise((done) => setTimeout(done, 5));
  await look("antigravity started");
  expect(seen[2]).toContain("Gemini 4 Neon");
  expect(seen[2]).not.toContain("GPT-6.2 Sol");
  expect(seen[3]).toContain("Gemini 4 Neon");
});
