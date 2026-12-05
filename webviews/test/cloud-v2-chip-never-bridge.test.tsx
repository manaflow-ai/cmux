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
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const OPUS = "claude/claude-opus-5-5";

/// The composer's chips for a chat on the Cloud v2 bridge, as acpmux lists the bridge: a harness named
/// "Cloud V2" beside the person's agents. `summary` is the chat's; `sessions` the pane's listed rows.
async function mountBridgeChat(summary: Record<string, unknown> | undefined, more: Record<string, unknown> = {}) {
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
    { id: "cloud-v2", name: "Cloud V2", models: [] },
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
      />
    );
  }
  root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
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
