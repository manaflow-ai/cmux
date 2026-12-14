// l10n-allow-file: test fixtures.
// Leo 2026-11-28: "Never silently change the model when reasoning effort is unsupported; show the
// incompatibility and keep the human's choice." acpmux starts a new chat on the model's own level when
// the person's saved level is one that model lacks, and reports it (`start.effortUnfit`,
// hub/start_defaults.rs); the composer chip keeps naming the person's level, marked, with a title
// saying the level the chat starts on.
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

/// `_acpmux/harnesses` with acpmux's start row (hub/start_defaults.rs): the saved effort, Max, is one
/// Haiku does not offer, so the chat starts on High and `effortUnfit` names the person's Max.
function harnessesReply(unfit = true) {
  return {
    defaultHarness: "claude",
    harnesses: {
      claude: {
        name: "Claude Code",
        family: "claude",
        models: [
          { id: "opus", name: "Opus 5.5" },
          { id: "haiku", name: "Haiku 5.5" },
        ],
        start: {
          model: "haiku",
          modelSource: "saved",
          effort: "high",
          effortSource: "catalog",
          ...(unfit ? { effortUnfit: { effort: "max", model: "haiku" } } : {}),
        },
      },
    },
  };
}

async function render(
  extra: { startLevel?: { harness: string; value: string }; cloud?: boolean; unfit?: boolean } = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { normalizeCatalog } = await import("../src/agent-session/acpmux/direct");
  type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    origin: "local",
    catalog: normalizeCatalog(harnessesReply(extra.unfit ?? true)),
    summary: { sessionId: "", harness: "claude", turnCount: 0, cwd: "/tmp/unfit", model: "haiku" },
    ...(extra.cloud ? { startsOnCloud: true } : {}),
  } as unknown as Snapshot;
  root ??= createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <div className="acpmux-composer-bar" data-footer-look="plain">
          <ComposerPickers
            snapshot={snapshot}
            onModel={() => undefined}
            onMode={() => undefined}
            onEffort={() => undefined}
            onHarness={() => undefined}
            harnessesListed
            showPlan={false}
            {...(extra.startLevel ? { startLevel: extra.startLevel } : {})}
          />
        </div>
      </QueryClientProvider>,
    );
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

const details = () =>
  [...host.querySelectorAll<HTMLElement>(".acpmux-model-detail[data-fit-forms~=full]")].map((el) => ({
    text: el.textContent,
    unfit: el.hasAttribute("data-effort-unfit"),
    title: el.getAttribute("title"),
  }));

test("acpmux's effortUnfit parses off the start row, and a malformed one is dropped", async () => {
  const { normalizeCatalog } = await import("../src/agent-session/acpmux/direct");
  expect(normalizeCatalog(harnessesReply())[0]!.start?.effortUnfit).toEqual({ effort: "max", model: "haiku" });
  const bad = harnessesReply();
  (bad.harnesses.claude.start as Record<string, unknown>).effortUnfit = { effort: "max" };
  expect(normalizeCatalog(bad)[0]!.start?.effortUnfit).toBeUndefined();
});

// Before/after state transition: saved Max the start model lacks -> the chip keeps Max, marked, and
// says the chat starts on High; the person picks High -> High, unmarked; no unfit -> High, unmarked.
test("the chip keeps the person's level the start model lacks, marked, until they pick one", async () => {
  await render();
  const before = details();
  expect(before).toHaveLength(1);
  expect(before[0]!.text).toBe("Max");
  expect(before[0]!.unfit).toBe(true);
  expect(before[0]!.title).toContain("Haiku 5.5");
  expect(before[0]!.title).toContain("High");

  await render({ startLevel: { harness: "claude", value: "high" } });
  expect(details()).toEqual([{ text: "High", unfit: false, title: null }]);

  await render({ unfit: false });
  expect(details()).toEqual([{ text: "High", unfit: false, title: null }]);
});

test("a Cloud start's chip never shows this Mac's unfit level", async () => {
  await render({ cloud: true });
  expect(host.querySelector("[data-effort-unfit]")).toBeNull();
});
