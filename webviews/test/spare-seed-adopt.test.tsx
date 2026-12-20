// l10n-allow-file: test fixture text, not shipped UI.
// A prewarmed spare New Tab page that a new chat adopts with its seed (`acpmux-seed-adopt`,
// AgentPaneSeedAdopter.swift). A chat gets its seed (its folder, the composer's first text, a prompt
// that goes by itself) with its page's handshake; the spare's handshake was answered before the chat's
// tab existed, so the host hands the seed over in one event afterwards. Before, the page had no way to
// take a seed after its handshake, so every seeded new chat built a page of its own and loaded,
// answered and connected cold (about 570 ms to its first frame at 30 workspaces, 2026-12-07).
// These hold:
// - the event's own task leaves New Tab and shows the chat view with the seed's draft in its composer;
// - the adopted page shows what the same chat's own page shows from a handshake that carried the seed;
// - what it draws next is reported as the page's first paint, a chat's (no New Tab report), so the
//   host shows the page only once it is that chat;
// - a seeded prompt goes by itself, as it does from a handshake;
// - an event with no seed changes nothing.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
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

const newTab = { template: "default", cwd: "/tmp/spare-project", projects: ["/tmp/spare-project"] };
const seed = { cwd: "/tmp/seeded-project", draft: "the seed's draft" };
const painted: Record<string, unknown>[] = [];

/// The pane on a host that answers with the in-page mock daemon: a spare New Tab page (`spare`), or
/// a new chat's own page whose handshake carries `seeded` (`new`).
async function mount(kind: "spare" | "new", seeded: Record<string, unknown> = seed) {
  if (kind === "spare") Object.assign(dom.window, { __cmuxNewTabContext: newTab });
  const ready =
    kind === "spare"
      ? { protocolVersion: 1, transport: "mock", newSession: true, machineName: "Mac", newTab }
      : { protocolVersion: 1, transport: "mock", newSession: true, machineName: "Mac", ...seeded };
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string; params?: Record<string, unknown> }) => {
            if (message.method === "pane.painted") painted.push(message.params ?? {});
            return Promise.resolve({
              ok: true,
              value:
                message.method === "ready"
                  ? ready
                  : message.method === "newTab.context" && kind === "spare"
                    ? { newTab }
                    : undefined,
            });
          },
        },
      },
    },
  });
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host);
  await act(async () => root!.render(<AcpmuxApp />));
}

async function adopt(detail: unknown) {
  const { SEED_ADOPT_EVENT } = await import("../src/agent-session/acpmux/newtab/seedAdoption");
  await act(async () => dom.window.dispatchEvent(new dom.window.CustomEvent(SEED_ADOPT_EVENT, { detail })));
}

const rows = () => host.querySelectorAll(TRANSCRIPT_ROW).length;
const dock = () => host.querySelector<HTMLElement>(".acpmux-dock");
const stage = () => host.querySelector<HTMLElement>(".acpmux-stage");
/// Seen: not parked (App.tsx PARKED_STYLE, visibility: hidden) nor display: none.
const shown = (element: HTMLElement | null) =>
  element !== null && element.style.display !== "none" && element.style.visibility !== "hidden";
const composerText = () =>
  (
    host.querySelector(".acpmux-composer-prompt") as { acpmuxMarkdownField?: { value(): string } } | null
  )?.acpmuxMarkdownField?.value() ?? "";
/// What the dock draws, the composer's chips (folder, harness, model, mode) among it.
const dockText = () => (dock()?.textContent ?? "").replace(/\s+/g, " ").trim();
const connected = () =>
  (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions?.["chat.seed"] !==
  undefined;
/// A spare as the host hands it out: its New Tab page drawn, its chat view built under it, its client connected.
async function readySpare() {
  await mount("spare");
  await until(() => host.querySelector(".nt-field") !== null, "the spare draws its New Tab page");
  await until(() => dock() !== null && stage() !== null, "the spare built the chat view");
  await until(connected, "the spare's client connects");
  await until(() => painted.length > 0, "the spare reports its New Tab page drawn");
}

afterEach(() => {
  painted.length = 0;
});

test("a seed adopt leaves New Tab in its own task and puts the seed's draft in the composer", async () => {
  await readySpare();
  const builtDock = dock()!;
  expect(shown(builtDock), "the chat view is hidden while New Tab shows").toBe(false);
  expect(composerText()).toBe("");

  const { focusedArea } = await import("../src/agent-session/acpmux/composerFocus");
  await adopt(seed);
  expect(host.querySelector(".nt-field"), "New Tab left in the adopt's task").toBeNull();
  expect(dock(), "the adopt showed the dock the spare built").toBe(builtDock);
  expect(shown(builtDock)).toBe(true);
  expect(shown(stage())).toBe(true);
  expect(
    focusedArea(dom.window.document.activeElement),
    "leaving New Tab on seed adopt moves DOM focus to the unparked chat composer instead of dropping to body",
  ).toBe("composer");
  await until(() => composerText() === seed.draft, "the seed's draft is the composer's text");
  expect(rows(), "a new chat has no rows").toBe(0);
}, 60_000);

test("the chat a spare took with its seed shows what that chat's own page shows", async () => {
  await mount("new");
  await until(() => host.querySelector(".acpmux-composer-prompt [contenteditable]") !== null, "the new chat's view");
  await until(() => composerText() === seed.draft, "its handshake's draft");
  await until(connected, "the new chat's client connects");
  await tick();
  const own = { dock: dockText(), composer: composerText() };
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();

  await readySpare();
  await adopt(seed);
  await until(() => composerText() === own.composer, "the composer's text is the seed's draft");
  await until(() => dockText() === own.dock, "the dock (folder, harness and model chips) is the seeded chat's own");
  expect(dockText()).toBe(own.dock);
  expect(composerText()).toBe(own.composer);
}, 60_000);

test("what the adopted page draws next is reported as its first paint, a chat's", async () => {
  await readySpare();
  // The New Tab page's own reports are the spare's; the seeded chat's is the next one.
  painted.length = 0;
  await adopt(seed);
  await until(() => painted.length > 0, "the page reports its first paint after the adopt");
  expect("newTabDrawn" in painted[0]!, "the report after the adopt is the New Tab page's").toBe(false);
}, 60_000);

test("a seeded prompt goes by itself from an adopt event, as from a handshake", async () => {
  const prompted = { cwd: "/tmp/seeded-project", prompt: "say hello from the seed" };
  await mount("new", prompted);
  await until(() => rows() > 0, "a handshake's seeded prompt goes by itself");
  await act(async () => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  painted.length = 0;

  await readySpare();
  expect(rows()).toBe(0);
  await adopt(prompted);
  expect(host.querySelector(".nt-field"), "New Tab left in the adopt's task").toBeNull();
  await until(() => rows() > 0, "the adopt event's seeded prompt goes by itself");
  expect(host.textContent ?? "").toContain(prompted.prompt);
  expect(composerText(), "the prompt went; it does not wait in the composer").toBe("");
}, 60_000);

test("an adopt event that hands nothing leaves the spare as it was", async () => {
  await readySpare();
  await adopt(undefined);
  await adopt("seed");
  expect(host.querySelector(".nt-field"), "the New Tab page stays").not.toBeNull();
  expect(shown(dock())).toBe(false);
}, 60_000);
