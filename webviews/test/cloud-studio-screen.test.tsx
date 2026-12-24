// l10n-allow-file: test fixtures.
// The Cloud chat is the local chat's screen: its frame, composer box and send slot, in its order.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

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
  "addEventListener",
  "removeEventListener",
  "dispatchEvent",
  "Range",
  "getSelection",
  "ResizeObserver",
  "IntersectionObserver",
  "matchMedia",
  "innerWidth",
  "innerHeight",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
class NoObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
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
    // The composer's editor starts by events on the global scope.
    addEventListener: dom.window.addEventListener.bind(dom.window),
    removeEventListener: dom.window.removeEventListener.bind(dom.window),
    dispatchEvent: dom.window.dispatchEvent.bind(dom.window),
    Range: dom.window.Range,
    getSelection: dom.window.getSelection.bind(dom.window),
    ResizeObserver: NoObserver,
    IntersectionObserver: NoObserver,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    innerWidth: 1024,
    innerHeight: 768,
  });
});

const { createRoot } = await importWithDom(() => import("react-dom/client"));
const { CloudStudioPage, CloudStudioScreen } = await importWithDom(
  () => import("../src/pages/cloud-studio/CloudStudioPage"),
);
const { STATE } = await importWithDom(() => import("../src/pages/cloud-studio/galleryFixture"));
const { pageHostClient, resetPageHostClientForTests } = await importWithDom(
  () => import("../src/agent-session/acpmux/pageHostClient"),
);
const { UiProvider } = await importWithDom(() => import("../src/ui/UiProvider"));

type State = typeof STATE;
afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});
let unmount: (() => void) | undefined;
afterEach(() => unmount?.());

async function draw(state: Partial<State>, draft = "") {
  const calls: [string, Record<string, unknown> | undefined][] = [];
  const root = document.createElement("div");
  document.body.append(root);
  const view = createRoot(root);
  await act(async () =>
    view.render(
      createElement(UiProvider, {
        container: root,
        children: createElement(CloudStudioScreen, {
          state: { ...STATE, ...state },
          draft,
          onDraft: () => {},
          onCall: (op, params) => calls.push([op, params]),
        }),
      }),
    ),
  );
  unmount = () => {
    act(() => view.unmount());
    root.remove();
    unmount = undefined;
  };
  return { root, calls };
}

test("a new chat is the local New Tab's screen, with nothing over its composer", async () => {
  const { root } = await draw({});
  const screen = root.querySelector('.acpmux-shell > .nt-screen[data-template="composer"]')!;
  // The sheet places the screen's first child: a header there pushed the composer off the window.
  expect(screen.firstElementChild!.className).toBe("nt-composer");
  expect(screen.querySelector(".nt-composer > .nt-above")!.textContent).toContain("sand-newt");
  // The controls are the box's, as New Tab's are.
  for (const part of [
    ".nt-field",
    ".nt-split-plus",
    ".nt-foot .acpmux-access",
    ".nt-foot .acpmux-model",
    // Outside its chrome area New Tab's sheet leaves the row unplaced.
    ".acpmux-chrome-area > .nt-pickers .nt-send",
  ])
    expect(screen.querySelector(`.nt-box ${part}`)).not.toBeNull();
  expect(root.querySelector("header, select")).toBeNull();
});

test("a chat with messages is the agent pane's stage and composer", async () => {
  const { root } = await draw({ sent: true });
  const main = root.querySelector(".acpmux-shell > .acpmux-main")!;
  expect([...main.children].map((child) => child.className)).toEqual(["acpmux-stage", "acpmux-dock"]);
  expect(root.querySelector(".acpmux-dock .acpmux-composer .acpmux-composer-box")).not.toBeNull();
  expect(root.querySelector(".nt-screen")).toBeNull();
});

test("Send carries the text, and is off while Cloud is away so no message is lost", async () => {
  const online = await draw({}, "Fix it");
  await act(async () => online.root.querySelector<HTMLButtonElement>(".acpmux-send-ready")!.click());
  expect(online.calls.find(([op]) => op === "submit")?.[1]).toEqual({ text: "Fix it" });
  unmount!();
  const away = await draw({ link: "missing", notice: "Cloud is already open in another copy of this app." }, "Fix it");
  expect(away.root.querySelector<HTMLButtonElement>(".acpmux-send")!.disabled).toBe(true);
  expect(away.root.querySelector(".ui-notice")!.textContent).toContain("already open");
  await act(async () => away.root.querySelector<HTMLButtonElement>(".ui-notice button")!.click());
  expect(away.calls.map(([op]) => op)).toEqual(["reconnect"]);
});

test("a question's choices answer it, and a running turn offers Stop", async () => {
  const question = {
    seq: 3,
    at: 0,
    kind: "approval",
    turn: "t1",
    id: "q1",
    label: "Run",
    text: "ls",
    choices: ["Allow", "Deny"],
  };
  const { root, calls } = await draw({ sent: true, busy: true, question });
  await act(async () => root.querySelector<HTMLButtonElement>(".acpmux-cancel")!.click());
  await act(async () => root.querySelectorAll<HTMLButtonElement>(".cloud-studio-notices button")[0]!.click());
  expect(calls).toEqual([
    ["cancel", undefined],
    ["answer", { id: "q1", text: "Allow" }],
  ]);
});

test("only Codex shows a permission control", async () => {
  expect((await draw({})).root.querySelector(".acpmux-access")).not.toBeNull();
  unmount!();
  expect((await draw({ agent: "claude", efforts: [], modes: [] })).root.querySelector(".acpmux-access")).toBeNull();
});

// The composer in the page asks for the page host's client as well. While the page had one of its own,
// the composer's took the receive hook, and the chat drew its first state and then never changed.
test("a new state still shows after the composer took its client", async () => {
  const source = await Bun.file(new URL("../src/pages/cloud-studio/main.tsx", import.meta.url)).text();
  expect(source).toContain("const client = pageHostClient();");
  const subs: number[] = [];
  const cmuxPage = {
    postMessage: async ({ t, id, stream }: { t: string; id: number; stream?: string }) => {
      if (t !== "sub") return { t: "ok", id, value: null };
      if (stream === "cmux.cloudStudio.state") subs.push(id);
      return { t: "ok", id, value: { sub: id } };
    },
  };
  Object.assign(scope, { webkit: { messageHandlers: { cmuxPage } } });
  const root = document.createElement("div");
  document.body.append(root);
  const view = createRoot(root);
  const client = pageHostClient();
  const push = (seq: number, state: Partial<State>) =>
    act(async () => {
      const receive = scope.__cmuxPageReceive as (event: object) => void;
      for (const sub of subs) receive({ t: "ev", sub, seq, data: { ...STATE, ...state } });
    });
  try {
    await act(async () =>
      view.render(
        createElement(UiProvider, {
          container: root,
          children: createElement(CloudStudioPage, { client }),
        }),
      ),
    );
    await push(1, { session: "s", model: "first-model", sent: true });
    expect(root.textContent).toContain("first-model");
    pageHostClient();
    await push(2, { session: "s", model: "second-model", sent: true });
    expect(root.textContent).toContain("second-model");
  } finally {
    act(() => view.unmount());
    root.remove();
    resetPageHostClientForTests();
    delete scope.webkit;
  }
});
