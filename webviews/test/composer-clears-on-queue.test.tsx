// An agent that steers takes Return into the running turn (it reads the prompt when its current
// step ends) and ⌘Return queues it for after the turn (Leo 2026-10-20). Its empty prompt keeps
// Claude desktop's "Type / for commands" and the Send button's tooltip names "↩ steer · ⌘↩ queue"
// (Leo 2026-11-03). The Quick Composer, whose ⌘Return opens the window, says "Steer this turn…". Nothing sent stops the turn: an agent
// that cannot take a prompt mid-turn queues on both keys and says "Queue a follow-up". An idle
// chat, and a running one whose composer cannot send (blocked), keep the usual placeholder.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { ComposerHandle } from "../src/agent-session/acpmux/Composer";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";
import type { SendBlock } from "../src/agent-session/acpmux/useFolderTrustAsk";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat, summary, user } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "KeyboardEvent",
  "InputEvent",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  const { window } = dom;
  Object.assign(scope, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: window.Node,
    Element: window.Element,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
    KeyboardEvent: window.KeyboardEvent,
    InputEvent: window.InputEvent,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  // Retained blocked drafts are persisted by Composer on unmount; each test starts a new chat.
  dom.window.localStorage.clear();
  host.replaceChildren();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function Chips() {
  return null;
}

async function render(
  snapshot: AcpmuxSnapshot,
  blocked?: SendBlock,
  extra: {
    blockSend?: boolean;
    authBlock?: string;
    authChecking?: boolean;
    onOpenInWindow?: () => void;
    handle?: React.Ref<ComposerHandle>;
    onSend?: (text: string, attachments?: unknown, steer?: boolean) => boolean;
    onStop?: () => void;
  } = {},
) {
  const { createRoot } = await import("react-dom/client");
  const { Composer } = await import("../src/agent-session/acpmux/Composer");
  root ??= createRoot(host);
  await act(async () =>
    root!.render(
      <Composer
        snapshot={snapshot}
        sessionId={snapshot.sessionId ?? snapshot.summary?.sessionId}
        chips={Chips}
        onSend={() => true}
        onStop={() => {}}
        onProject={() => {}}
        onNewChat={() => {}}
        localName="studio"
        projectChoices={[{ cwd: "/Users/you/src/app", label: "app" }]}
        blocked={blocked}
        {...extra}
      />,
    ),
  );
}

const shown = () => host.querySelector(".acpmux-md-placeholder")?.textContent;

function started(fields: Partial<AcpmuxSnapshot> = {}): AcpmuxSnapshot {
  const snapshot = noChat([], {
    sessionId: "chat",
    summary: { sessionId: "chat", harness: "claude", cwd: "/Users/you/src/app", turnCount: 1 },
    rows: [user("Add retries", 1)],
    ...fields,
  });
  return snapshot;
}

const steering = (fields: Partial<AcpmuxSnapshot> = {}) => {
  const snapshot = started(fields);
  return { ...snapshot, summary: { ...snapshot.summary!, steering: true } };
};

const sendTitle = () => host.querySelector<HTMLButtonElement>(".acpmux-send:not(.acpmux-cancel)")?.title;

const draft = (handle: ComposerHandle) => handle.draftText();

async function sendWith(snapshot: AcpmuxSnapshot, fill: (handle: ComposerHandle) => void, command = false) {
  const sent: string[] = [];
  let handle: ComposerHandle | null = null;
  await render(snapshot, undefined, {
    handle: (value) => void (handle = value),
    onSend: (text) => {
      sent.push(text);
      return true;
    },
  });
  await act(async () => fill(handle!));
  const field = host.querySelector<HTMLElement>("[role=combobox]")!;
  await act(async () => {
    field.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", metaKey: command, bubbles: true, cancelable: true }));
  });
  for (let turn = 0; turn < 20; turn++) await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  return { sent, draft: draft(handle!), dom: host.querySelector("[contenteditable]")?.textContent ?? null, value: (host.querySelector(".acpmux-md-field") as any)?.acpmuxMarkdownField?.value() };
}

test("probe plain", async () => {
  console.log(JSON.stringify(await sendWith(steering({ isWorking: true }), (h) => h.restore("why doesnt cmux own this?", []))));
});
test("probe quote", async () => {
  console.log(
    JSON.stringify(
      await sendWith(steering({ isWorking: true }), (h) => {
        h.quoteReply("> some quoted line");
        h.restore("why doesnt cmux own this?", [], true);
      }),
    ),
  );
});
test("probe quote queue", async () => {
  console.log(
    JSON.stringify(
      await sendWith(started({ isWorking: true }), (h) => {
        h.quoteReply("> some quoted line");
      }, true),
    ),
  );
});
