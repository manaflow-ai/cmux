// l10n-allow-file: test fixture text, not shipped UI.
// A New Tab page's paint report (`pane.painted` with `newTabDrawn: true`) is what ends the host's paint hold over a
// cold Cmd-T and takes the New Tab picture away. It came one frame after the New Tab chunk loaded, before the screen's
// composer drew: on build v4 the page's own first-contentful-paint came 55 ms after the report, and the window showed
// the new tab's cell over an empty page body for 4 to 33 frames (2026-12-04). The report now waits for the composer:
// its field exists (COMPOSER_READY_EVENT) and the document's fonts are ready. Held here through the page's own route
// (the real App, its New Tab context, the host's message handler):
// - while the fonts are not ready, the page posts no `newTabDrawn: true`, though its chunk and composer are in;
// - once they are, it posts one, and the composer is in the document then.
// The message's name and its field keep their meaning (a stricter time): an older host ends its hold at it as before.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, { had: boolean; value: unknown }>();
let dom: JSDOM;
let host: HTMLElement;
let root: Root | undefined;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    location: dom.window.location,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key))
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  for (const [key, value] of Object.entries(replacements)) {
    saved.set(key, { had: key in scope, value: scope[key] });
    scope[key] = value;
  }
  Object.assign(dom.window, { matchMedia: replacements.matchMedia });
  // jsdom lays nothing out and its Range has no rects: ProseMirror measures one to scroll.
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(dom.window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  dom.window.sessionStorage.clear();
  delete (dom.window as unknown as { __cmuxNewTabContext?: unknown }).__cmuxNewTabContext;
});

afterAll(async () => {
  (await import("../src/agent-session/acpmux/newtab/chatStore")).markMockPage(false);
  await settleReact();
  dom.window.close();
  for (const [key, entry] of saved) {
    if (entry.had) scope[key] = entry.value;
    else delete scope[key];
  }
});

const tick = () =>
  act(async () => {
    await new Promise((done) => setTimeout(done, 0));
  });
async function until(check: () => boolean, what: string, within = 15_000) {
  const deadline = Date.now() + within;
  while (!check() && Date.now() < deadline) await tick();
  expect(check(), what).toBe(true);
}


const newTab = { template: "default", cwd: "/tmp/new-tab-report", projects: ["/tmp/new-tab-report"] };
const painted: { newTabDrawn?: boolean; composer: boolean }[] = [];
let composerReady = 0;

/// The document's font set, whose `ready` the test settles.
function holdFonts() {
  let settle = () => {};
  const ready = new Promise<void>((done) => {
    settle = done;
  });
  Object.defineProperty(dom.window.document, "fonts", { value: { ready }, configurable: true });
  return settle;
}

/// A cold New Tab page (the host's New Tab context at document start) on the in-page mock daemon.
async function mountNewTab() {
  Object.assign(dom.window, { __cmuxNewTabContext: newTab });
  const ready = { protocolVersion: 1, transport: "mock", newSession: true, machineName: "Mac", newTab };
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string; params?: { newTabDrawn?: boolean } }) => {
            if (message.method === "pane.painted")
              painted.push({ newTabDrawn: message.params?.newTabDrawn, composer: host.querySelector(".nt-field") !== null });
            return Promise.resolve({
              ok: true,
              value:
                message.method === "ready"
                  ? ready
                  : message.method === "newTab.context"
                    ? { newTab }
                    : message.method === "chat.scrollAnchor.get"
                      ? null
                      : undefined,
            });
          },
        },
      },
    },
  });
  const { COMPOSER_READY_EVENT } = await import("../src/agent-session/acpmux/composerFocus");
  dom.window.addEventListener(COMPOSER_READY_EVENT, () => composerReady++);
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
}

afterEach(() => {
  painted.length = 0;
  composerReady = 0;
  delete (dom.window.document as unknown as { fonts?: unknown }).fonts;
});

test("a New Tab page reports itself drawn only once its composer is drawn", async () => {
  const fontsReady = holdFonts();
  await mountNewTab();
  await until(() => host.querySelector(".nt-field") !== null && composerReady > 0, "the New Tab page draws its composer");
  for (let turn = 0; turn < 20; turn++) await tick();
  const early = painted.filter((report) => report.newTabDrawn === true);
  expect(early, "the page said its New Tab screen drew while the composer's fonts were not ready").toEqual([]);
  await act(async () => fontsReady());
  await until(() => painted.some((report) => report.newTabDrawn === true), "the page reports its New Tab screen drawn");
  const report = painted.find((entry) => entry.newTabDrawn === true);
  expect(report?.composer, "the report came with no composer in the document").toBe(true);
}, 60_000);
