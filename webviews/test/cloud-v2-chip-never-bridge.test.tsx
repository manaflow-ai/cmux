// l10n-allow-file: test fixtures.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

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
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols")) popup.remove();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const OPUS = "claude/claude-opus-5-5";

/// The composer's chips for a chat on the Cloud v2 bridge, as acpmux lists the bridge: a harness named
/// "Cloud V2" beside the person's agents. `summary` is the chat's; `sessions` the pane's listed rows.
async function mountBridgeChat(
  summary: Record<string, unknown> | undefined,
  more: Record<string, unknown> = {},
  served?: unknown,
) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/modelCatalogData");
  type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
  const catalog = [
    ...BUNDLED_MODEL_CATALOG.harnesses.map((entry) => ({
      id: entry.id,
      name: entry.name,
      family: entry.families[0],
      models: entry.models.map((model) => ({ id: model.id, name: model.name })),
    })),
    {
      id: "cloud-v2",
      name: "Cloud V2",
      // The bridge profile lists every agent's models (bridge.ts `sessionState`, before a thread exists).
      models: [
        { id: OPUS, name: OPUS },
        { id: "claude/claude-fable-5-2", name: "claude/claude-fable-5-2" },
        { id: "codex/default", name: "Codex default" },
      ],
    },
  ] as Snapshot["catalog"];
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    ...(summary ? { summary: { harness: "cloud-v2", turnCount: 0, ...summary } } : {}),
    ...more,
  } as Snapshot;
  function Host() {
    const picker = usePickerCatalog(snapshot.catalog, { harness: "cloud-v2" });
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        showPlan={false}
        harnessesListed
      />
    );
  }
  const { CloudServedContext } = await import("../src/agent-session/acpmux/cloudServed");
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <CloudServedContext.Provider value={served ? { served: served as never } : undefined}>
          <Host />
        </CloudServedContext.Provider>
      </QueryClientProvider>,
    );
  });
}

const chip = () => host.querySelector('[data-menu="Model"]')?.getAttribute("title") ?? "";
/// Everything the chips say or name: their text, titles and labels.
const said = () =>
  [
    host.textContent ?? "",
    ...[...host.querySelectorAll("[title],[aria-label]")].map(
      (node) => `${node.getAttribute("title") ?? ""} ${node.getAttribute("aria-label") ?? ""}`,
    ),
  ].join("\n");
const neverBridge = () => {
  expect(said()).not.toContain("Cloud V2");
  expect(said()).not.toMatch(/\bCV\b/);
};

// The person's screenshot (2026-12-05): a Cloud v2 chat whose session was open and had said no model yet drew the
// bridge profile on its model chip, "CV Cloud V2".
test("a bridge session that has said no model yet names the last Cloud v2 chat's model, never the bridge", async () => {
  const { rememberCloudV2Model } = await import("../src/agent-session/acpmux/cloudV2");
  rememberCloudV2Model(OPUS);
  await mountBridgeChat({ sessionId: "s-open" });
  expect(chip()).toContain("Opus 5.5");
  neverBridge();
});

test("with nothing known of the agent, the chip reads its plain word, never the bridge", async () => {
  await mountBridgeChat({ sessionId: "s-unknown" });
  expect(chip()).not.toBe("");
  neverBridge();
});

test("a chat reopened after a relaunch names the model it last showed before the bridge says one", async () => {
  const { rememberChatChips } = await import("../src/agent-session/acpmux/chatChipMemory");
  rememberChatChips("s-kept", { harness: "cloud-v2", model: OPUS, effort: "high" });
  // Attached, silent.
  await mountBridgeChat({ sessionId: "s-kept", turnCount: 3 });
  expect(chip()).toContain("Opus 5.5");
  neverBridge();
  act(() => root?.unmount());
  host.replaceChildren();
  // Still opening: the pane names the chat, acpmux has attached none.
  await mountBridgeChat(undefined, {
    sessionId: "s-kept",
    sessions: [{ sessionId: "s-kept", harness: "cloud-v2", title: "t" }],
  });
  expect(chip()).toContain("Opus 5.5");
  neverBridge();
});

test("a refused start keeps the picked model on the chip", async () => {
  await mountBridgeChat({
    sessionId: "s-refused",
    model: OPUS,
    cloudV2: { refusal: { code: "cloud_setup_required", message: "Set up Cloud" } },
  });
  expect(chip()).toContain("Opus 5.5");
  neverBridge();
});

test("a running bridge chat names its model as its agent does", async () => {
  await mountBridgeChat({
    sessionId: "s-run",
    model: OPUS,
    turnCount: 1,
    models: [{ id: OPUS, name: OPUS }],
  });
  expect(chip()).toContain("Opus 5.5");
  neverBridge();
});

const menu = () => dom.window.document.querySelector<HTMLElement>(".acpmux-cols");
const nextFrame = () =>
  act(async () => {
    await new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
    await new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
  });
/// A mouse click as WebKit delivers it (model-button-opens.test.tsx).
async function click(button: HTMLElement) {
  const View = dom.window as unknown as { PointerEvent?: typeof MouseEvent; MouseEvent: typeof MouseEvent };
  const pointer = (type: string) => {
    const event = new (View.PointerEvent ?? View.MouseEvent)(type, { bubbles: true, cancelable: true, button: 0 });
    for (const [key, value] of Object.entries({ pointerType: "mouse", pointerId: 1, isPrimary: true }))
      Object.defineProperty(event, key, { value });
    return event;
  };
  const mouse = (type: string, detail = 0) =>
    new View.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, detail });
  await act(async () => void button.dispatchEvent(pointer("pointerdown")));
  await act(async () => void button.dispatchEvent(mouse("mousedown")));
  await act(async () => void button.dispatchEvent(pointer("pointerup")));
  await act(async () => void button.dispatchEvent(mouse("mouseup")));
  await act(async () => void button.dispatchEvent(mouse("click", 1)));
  await nextFrame();
}

// The person's screenshot (2026-12-05): a running Claude chat's model menu drew the bridge's "CV" on the
// account's corner, a "C" tab with no mark, and "Codex default" among Claude's models.
test("a running bridge chat's model menu is its agent's: no bridge mark or name, no other agent's models", async () => {
  await mountBridgeChat({
    sessionId: "s-menu",
    model: OPUS,
    turnCount: 2,
    configOptions: [
      {
        id: "effort",
        name: "Effort",
        category: "thought_level",
        currentValue: "medium",
        options: ["low", "medium", "high"].map((value) => ({ value, name: value })),
      },
    ],
  });
  await click(host.querySelector<HTMLButtonElement>('button[data-menu="Model"]')!);
  const open = menu();
  expect(open).not.toBeNull();
  const text = [
    open!.textContent ?? "",
    ...[...open!.querySelectorAll("[title],[aria-label]")].map(
      (node) => `${node.getAttribute("title") ?? ""} ${node.getAttribute("aria-label") ?? ""}`,
    ),
  ].join("\n");
  expect(text).toContain("Opus 5.5");
  expect(text).toContain("Fable 5.2");
  expect(text).not.toContain("Codex");
  expect(text).not.toContain("Cloud V2");
  expect(text).not.toMatch(/\bCV\b/);
});

test("an opened v2 chat names its Cloud setup-token account instead of this Mac's auth source", async () => {
  await mountBridgeChat(
    { sessionId: "s-account", model: OPUS, turnCount: 2, authSource: "SR2 token" },
    {},
    {
      runnableFamilies: ["claude", "codex"],
      families: { claude: true },
      accounts: { claude: { id: "claude-token-work", label: "Work setup token", kind: "claude-token" } },
    },
  );
  await click(host.querySelector<HTMLButtonElement>('button[data-menu="Model"]')!);
  const avatar = dom.window.document.querySelector<HTMLButtonElement>(".acpmux-cols-profile");
  expect(avatar?.getAttribute("aria-label")).toBe("Claude Code · Account: Work setup token");
  await click(avatar!);
  const text = dom.window.document.body.textContent ?? "";
  expect(text).toContain("Work setup token");
  expect(text).not.toContain("SR2 token");
  expect(text).not.toContain("CLI login");
  neverBridge();
});

test("a v2 chat waiting for its model names the same agent and Cloud account as its remembered pill", async () => {
  const { rememberCloudV2Model } = await import("../src/agent-session/acpmux/cloudV2");
  rememberCloudV2Model(OPUS);
  await mountBridgeChat(
    { sessionId: "s-pending-account" },
    {},
    {
      runnableFamilies: ["claude", "codex"],
      families: { claude: true },
      accounts: { claude: { id: "work-token", label: "Work setup token", kind: "claude-token" } },
    },
  );
  expect(chip()).toContain("Opus 5.5");
  await click(host.querySelector<HTMLButtonElement>('button[data-menu="Model"]')!);
  expect(dom.window.document.querySelector(".acpmux-cols-profile")?.getAttribute("aria-label")).toBe(
    "Claude Code · Account: Work setup token",
  );
  neverBridge();
});
