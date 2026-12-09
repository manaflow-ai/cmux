// The folder trust question folds out only on the chat it stood open on (trustFold.ts). A film of
// 2026-12-08: a click from one chat to another; the clicked chat took the pool's spare New Tab page,
// which had asked about the folder of the chat then on screen, and for two frames that question
// stood, dim, above the clicked chat's composer. By count: trust cards drawn for a chat that is not
// the one the question was open on = 0, in the render the chat changes in.
import { afterEach, expect, test } from "bun:test";
import { act, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { foldMotion } from "./conversation/fold";
import type { TrustSource } from "./folderTrust";
import { useTrustFold } from "./trustFold";
import { useFolderTrustAsk, type FolderTrustAsk } from "./useFolderTrustAsk";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "localStorage",
  "IS_REACT_ACT_ENVIRONMENT",
];
const reducedMotion = foldMotion.reducedMotion;

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  // The page's motion is on: a fold plays its fade (fold.ts `motionAllowed`).
  foldMotion.reducedMotion = () => false;
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  foldMotion.reducedMotion = reducedMotion;
});

async function render(node: ReactNode): Promise<HTMLElement> {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(node);
  });
  return container;
}

/// Each fade a fold starts, held until the test ends it (`onfinish`).
type Played = { onfinish: (() => void) | null; oncancel: (() => void) | null; cancel: () => void };
function playFolds(): Played[] {
  const played: Played[] = [];
  dom!.window.HTMLElement.prototype.animate = function () {
    const animation: Played & { currentTime: number; effect: null } = {
      onfinish: null,
      oncancel: null,
      currentTime: 0,
      effect: null,
      cancel() {
        animation.oncancel?.();
      },
    };
    played.push(animation);
    return animation as never;
  } as never;
  return played;
}

/// App's wiring of the bottom stack's trust card: drawn while the fold is present, inert once closed.
function Card({ trust }: { trust: ReturnType<typeof useTrustFold> }) {
  return trust.fold.present && trust.shown ? (
    <div
      ref={trust.fold.ref}
      className="acpmux-trust-fold"
      inert={!trust.open || undefined}
      data-folder={trust.shown.cwd}
    />
  ) : null;
}

function Stack({ ask, chat }: { ask: FolderTrustAsk | undefined; chat: string }) {
  const trust = useTrustFold(ask, chat);
  return <Card trust={trust} />;
}

const cards = (container: HTMLElement) => [...container.querySelectorAll<HTMLElement>(".acpmux-trust-fold")];

const LEFT = "/work/reconnect-port-152";
const CLICKED = "/work/reconnect-port-104";
const asked: FolderTrustAsk = { cwd: LEFT, state: "ask" };
const trusted: FolderTrustAsk = { cwd: LEFT, state: "decided", level: "trusted" };
const askedOfClicked: FolderTrustAsk = { cwd: CLICKED, state: "ask" };

test("a question answered on its own chat folds out there, inert, then goes", async () => {
  const container = await render(<Stack ask={asked} chat="chat-152" />);
  expect(cards(container)).toHaveLength(1);
  expect(cards(container)[0]!.hasAttribute("inert")).toBe(false);
  const played = playFolds();
  await act(async () => root!.render(<Stack ask={trusted} chat="chat-152" />));
  // The answer's frame: the last question is still drawn, inert, and one fade plays.
  expect(cards(container)).toHaveLength(1);
  expect(cards(container)[0]!.dataset.folder).toBe(LEFT);
  expect(cards(container)[0]!.hasAttribute("inert")).toBe(true);
  expect(played).toHaveLength(1);
  await act(async () => played[0]!.onfinish?.());
  expect(cards(container)).toHaveLength(0);
});

test("a question that stood open on another chat is not drawn on the next chat: 0 cards, 0 fades", async () => {
  // The page asks about the folder of the chat then on screen (a spare New Tab page).
  const container = await render(<Stack ask={asked} chat="new-tab" />);
  expect(cards(container)).toHaveLength(1);
  const played = playFolds();
  // Another chat adopts the page: the question closes in the render the chat changes in.
  await act(async () => root!.render(<Stack ask={undefined} chat="chat-104" />));
  expect(cards(container)).toHaveLength(0);
  expect(played).toHaveLength(0);
});

test("a folder answered elsewhere while the chat changes leaves no card either", async () => {
  const container = await render(<Stack ask={asked} chat="new-tab" />);
  const played = playFolds();
  await act(async () => root!.render(<Stack ask={trusted} chat="chat-152" />));
  expect(cards(container)).toHaveLength(0);
  expect(played).toHaveLength(0);
});

test("the next chat's own open question is drawn at once, and folds out on that chat", async () => {
  const container = await render(<Stack ask={asked} chat="chat-152" />);
  const played = playFolds();
  await act(async () => root!.render(<Stack ask={askedOfClicked} chat="chat-104" />));
  expect(cards(container)).toHaveLength(1);
  expect(cards(container)[0]!.dataset.folder).toBe(CLICKED);
  expect(cards(container)[0]!.hasAttribute("inert")).toBe(false);
  expect(played).toHaveLength(0);
  // Closed on the chat it stood open on: its own fold, with its own folder.
  await act(async () => root!.render(<Stack ask={undefined} chat="chat-104" />));
  expect(cards(container)).toHaveLength(1);
  expect(cards(container)[0]!.dataset.folder).toBe(CLICKED);
  expect(cards(container)[0]!.hasAttribute("inert")).toBe(true);
  expect(played).toHaveLength(1);
  await act(async () => played[0]!.onfinish?.());
  expect(cards(container)).toHaveLength(0);
});

/// The page's own trust read (useFolderTrustAsk) under the card, as App wires the two.
function Page({ source, chat }: { source: TrustSource; chat: Parameters<typeof useFolderTrustAsk>[1] }) {
  const asked = useFolderTrustAsk(source, chat);
  const trust = useTrustFold(asked.ask, asked.chat);
  return <Card trust={trust} />;
}

test("a page that asked as a New Tab page and is adopted by a chat draws 0 trust cards", async () => {
  let answer: () => void = () => {};
  const source: TrustSource = {
    get: (cwd: string) =>
      new Promise((resolve) => {
        answer = () => resolve({ cwd, level: "unknown" });
      }),
    set: async () => ({}),
  };
  // A New Tab page with the folder of the chat on screen: its read asks.
  const folder = "/work/asked-by-the-spare-page";
  const newTab = { cwd: folder, family: "codex", prompts: 0, authority: "local", visit: "visit-new-tab" };
  const container = await render(<Page source={source} chat={newTab} />);
  await act(async () => answer());
  await act(async () => {});
  expect(cards(container)).toHaveLength(1);
  expect(cards(container)[0]!.dataset.folder).toBe(folder);
  const played = playFolds();
  // The adoption's render: the page drops its draft folder and the client's visit is the chat's.
  const adopted = { sessionId: "chat-104", family: "codex", prompts: 0, authority: "local", visit: "visit-chat-104" };
  await act(async () => root!.render(<Page source={source} chat={adopted} />));
  expect(cards(container)).toHaveLength(0);
  expect(played).toHaveLength(0);
});
