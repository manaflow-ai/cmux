// l10n-allow-file: test fixture prompts, replies and titles, not shipped UI.
//
// cmux#76210: after a follow-up was sent in a Cloud chat it showed in the transcript and the agent
// ran ("Working for 3s"), but the composer held the sent words. A composer can open with a prompt it
// did not type: the draft the host hands the page (a chat opened with what its New Tab held, such as
// the follow-up typed while a Cloud start ran), or the prompt a relaunch copy showed (restoredDraft.ts),
// which stands in until acpmux's draft read answers, and a Cloud chat whose machine is away never
// answers it. Both are meant to fill the prompt once. The pane kept them after the person sent the
// prompt, and a composer drawn again (the chat view rebuilt, a session shown again) put the sent words
// back.
//
// The whole pane (AcpmuxApp, jsdom) runs against a fake acpmux over the page's own socket. The person
// sends the prompt the composer opened with, the agent runs, and the chat view is rebuilt (the
// Harnesses page opens over it and closes). The composer must stay empty.
import { afterAll, afterEach, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { settleReact, teardownDom } from "./support/domTeardown";
setDefaultTimeout(60_000);

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "https://cmux.test/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  location: dom.window.location,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  KeyboardEvent: dom.window.KeyboardEvent,
  MouseEvent: dom.window.MouseEvent,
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
  sessionStorage: dom.window.sessionStorage,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
const savedSocket = { had: "WebSocket" in scope, value: scope.WebSocket };

const CHAT = "0190a000-0000-7000-8000-00000000d0d0";
const START = Date.UTC(2026, 10, 22, 23, 0, 0);
const FIRST_PROMPT = "Look at the retry path";
const FIRST_REPLY = "Retry added to the upload path.";

type Recorded = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: unknown };

/// acpmux as the page's sockets reach it. While `refusing`, every connect fails (acpmux gone or
/// restarting); otherwise a socket answers the chat. `drop()` closes every open socket under the page.
/// A prompt is recorded and logged into the chat as acpmux logs it, so a later attach has it.
class Daemon {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSING = 2;
  static CLOSED = 3;
  static refusing = false;
  static refused = 0;
  static open = new Set<Daemon>();
  /// Every request answered, by method, in order.
  static answered: string[] = [];
  /// Every `session/prompt` acpmux got, in order: its prompt id and its text.
  static prompts: { promptId: string; text: string }[] = [];
  static history: Recorded[] = [];
  static draft = "";
  static variant: Record<string, unknown> = {};
  /// Whether acpmux's draft read fails (a Cloud chat whose machine does not answer it).
  static draftReadFails = false;
  /// Whether acpmux sends `_acpmux/prompt_accepted` (a relayed chat's may not), and how long `session/prompt` takes to answer (it answers at the turn's end).
  static acceptNotice = true;
  /// The draft the host hands the page with its handshake (a chat opened with an inherited draft).
  static seed = "";
  static promptAnswerMs = 1;

  static reset(): void {
    Daemon.acceptNotice = true;
    Daemon.promptAnswerMs = 1;
    Daemon.refusing = false;
    Daemon.refused = 0;
    Daemon.open.clear();
    Daemon.answered = [];
    Daemon.prompts = [];
    Daemon.draft = "";
    Daemon.history = [
      record("mux", "user_message", { text: FIRST_PROMPT, promptId: "p-0", turnId: "turn-0" }),
      record("mux", "turn_started", { promptId: "p-0", turnId: "turn-0" }),
      record("in", "agent_message_chunk", say(FIRST_REPLY)),
      record("mux", "turn_result", { status: "completed", turnId: "turn-0" }),
    ];
  }

  static drop(): void {
    for (const socket of Daemon.open) {
      socket.readyState = 3;
      socket.onclose?.({ code: 1006, reason: "", wasClean: false });
    }
    Daemon.open.clear();
  }

  readyState = 0;
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: ((event?: unknown) => void) | null = null;
  onmessage: ((message: { data: string }) => void) | null = null;

  constructor() {
    setTimeout(() => {
      if (Daemon.refusing) {
        Daemon.refused += 1;
        this.readyState = 3;
        this.onerror?.();
        this.onclose?.({ code: 1006, reason: "", wasClean: false });
        return;
      }
      this.readyState = 1;
      Daemon.open.add(this);
      this.onopen?.();
    }, 5);
  }

  send(raw: string): void {
    const message = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
    if (message.id === undefined) return;
    const lastSeq = Daemon.history.at(-1)?.seq ?? 0;
    let result: unknown = {};
    let after: (() => void) | undefined;
    let delay = 1;
    let error: { code: number; message: string; data?: unknown } | undefined;
    switch (message.method) {
      case "initialize":
        result = { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
        break;
      case "_acpmux/watch":
        result = { sessions: [summary()] };
        break;
      case "_acpmux/attach": {
        const from = typeof message.params?.afterSeq === "number" ? message.params.afterSeq : 0;
        result = {
          session: summary(),
          lastSeq,
          events: Daemon.history.filter((event) => event.seq > from),
          hasMore: false,
        };
        break;
      }
      case "_acpmux/events": {
        const from = Number(message.params?.afterSeq ?? 0);
        const before = Number(message.params?.beforeSeq ?? Infinity);
        result = {
          events: Daemon.history.filter((event) => event.seq > from && event.seq < before),
          hasMore: false,
          lastSeq,
        };
        break;
      }
      case "_acpmux/draft_get":
        if (Daemon.draftReadFails) error = { code: -32000, message: "peer unreachable" };
        else result = { draft: Daemon.draft };
        break;
      case "_acpmux/draft_set":
        if (typeof message.params?.text === "string") Daemon.draft = message.params.text;
        result = {};
        break;
      case "acp.trust.get":
        result = { cwd: summary().cwd, level: "trusted", harnesses: { claude: "trusted" } };
        break;
      case "session/prompt": {
        const promptId = String(message.params?._meta?.acpmux?.promptId ?? "");
        const blocks = (message.params?.prompt ?? []) as { type?: string; text?: string }[];
        const text = blocks
          .filter((block) => block.type === "text")
          .map((block) => block.text ?? "")
          .join("");
        Daemon.prompts.push({ promptId, text });
        const turnId = `turn-${Daemon.prompts.length}`;
        const logged = [
          record("mux", "user_message", { text, promptId, turnId }),
          record("mux", "turn_started", { promptId, turnId }),
          record("in", "agent_message_chunk", say(`Reply ${Daemon.prompts.length}.`)),
          record("mux", "turn_result", { status: "completed", turnId }),
        ];
        setTimeout(() => {
          if (Daemon.acceptNotice) this.notify("_acpmux/prompt_accepted", { sessionId: CHAT, promptId });
          for (const event of logged.slice(0, 2)) this.notify("_acpmux/event", event);
        }, 1);
        after = () => {
          for (const event of logged.slice(2)) this.notify("_acpmux/event", event);
        };
        result = { stopReason: "end_turn" };
        delay = Daemon.promptAnswerMs;
        break;
      }
    }
    setTimeout(() => {
      if (this.readyState !== 1) return;
      Daemon.answered.push(message.method);
      after?.();
      this.onmessage?.({
        data: JSON.stringify(
          error ? { jsonrpc: "2.0", id: message.id, error } : { jsonrpc: "2.0", id: message.id, result },
        ),
      });
    }, delay);
  }

  close(): void {
    Daemon.open.delete(this);
    this.readyState = 3;
  }

  private notify(method: string, params: unknown): void {
    if (this.readyState === 1) this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method, params }) });
  }
}

function record(dir: string, kind: string, msg: unknown): Recorded {
  const seq = (Daemon.history?.at(-1)?.seq ?? 0) + 1;
  const event = { sessionId: CHAT, seq, at: START + seq * 1000, dir, kind, msg };
  Daemon.history = [...(Daemon.history ?? []), event];
  return event;
}

function say(text: string) {
  return {
    method: "session/update",
    params: { sessionId: CHAT, update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  };
}

function summary() {
  return {
    sessionId: CHAT,
    cwd: "/home/dev/project",
    title: "Retry path",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 1 + Daemon.prompts.length,
    createdAt: START,
    updatedAt: Daemon.history.at(-1)?.at ?? START,
    ...Daemon.variant,
  };
}

beforeAll(() => {
  Object.assign(scope, replacements);
  (dom.window as unknown as { matchMedia: unknown }).matchMedia = replacements.matchMedia;
  // jsdom has no layout. A tall viewport mounts every row of this small chat.
  Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 10_000 });
  Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
  // ProseMirror measures a Range to scroll; jsdom's has no rects.
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  Object.assign(dom.window.Range.prototype, {
    getClientRects: () => Object.assign([box()], { item: () => box() }),
    getBoundingClientRect: box,
  });
  scope.WebSocket = Daemon;
  (dom.window as unknown as { WebSocket: unknown }).WebSocket = Daemon;
});

const { act } = await import("react");
let root: import("react-dom/client").Root | undefined;

afterEach(async () => {
  Daemon.seed = "";
  Daemon.variant = {};
  Daemon.draftReadFails = false;
  await act(async () => root?.unmount());
  root = undefined;
  Daemon.drop();
  doc().getElementById("root")!.replaceChildren();
  await settleReact();
  const globals = dom.window as unknown as Record<string, unknown>;
  for (const key of ["cmuxAcpmuxActions", "webkit"]) delete globals[key];
  dom.window.sessionStorage.clear();
  dom.window.localStorage.clear();
  (await import("../src/agent-session/acpmux/tailCache")).resetKeptTailsForTests();
  for (const key of [RESTORED_CHAT, RESTORED_DRAFT]) delete globals[key];
  (await import("../src/agent-session/acpmux/chatSnapshot/restoredDraft")).resetRestoredDraftsForTests();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
  if (savedSocket.had) scope.WebSocket = savedSocket.value;
  else delete scope.WebSocket;
});

const doc = () => dom.window.document;
const host = () => doc().getElementById("root")!;
const actions = () => (dom.window as unknown as { cmuxAcpmuxActions?: Record<string, unknown> }).cmuxAcpmuxActions;

type FieldElement = HTMLElement & { acpmuxMarkdownField?: { value(): string; type(text: string): unknown } };
const promptElement = () => host().querySelector<FieldElement>(".acpmux-composer-prompt");
const editable = () => promptElement()?.querySelector<HTMLElement>("[contenteditable]") ?? undefined;
const promptField = () => (editable() ? promptElement()?.acpmuxMarkdownField : undefined);
const composerText = () => promptField()?.value() ?? "";

const step = async (body: () => unknown) => {
  await act(async () => void (await body()));
};
const tick = () => step(() => new Promise((done) => setTimeout(done, 0)));
async function until(check: () => boolean, what: string, within = 20_000) {
  const deadline = Date.now() + within;
  while (!check() && Date.now() < deadline) await tick();
  expect(check(), what).toBe(true);
}

/// The pane on the chat, connected: its composer up and its actions installed.
async function mount() {
  Daemon.reset();
  Object.assign(dom.window, {
    webkit: {
      messageHandlers: {
        agentSession: {
          postMessage: (message: { method: string }) =>
            Promise.resolve({
              ok: true,
              value:
                message.method === "ready"
                  ? {
                      protocolVersion: 1,
                      transport: "acpmux-websocket",
                      endpoint: "ws://acpmux.test/",
                      token: "t",
                      sessionId: CHAT,
                      machineName: "Mac",
                      ...(Daemon.seed ? { draft: Daemon.seed } : {}),
                    }
                  : message.method === "transport.gesture"
                    ? { ticket: "ticket-1" }
                    : null,
            }),
        },
      },
    },
  });
  const { createRoot } = await import("react-dom/client");
  const { AcpmuxApp } = await import("../src/agent-session/acpmux/App");
  root = createRoot(host());
  await step(() => root!.render(<AcpmuxApp />));
  await until(
    () => Boolean(actions()?.["chat.send"]) && promptField() !== undefined && host().textContent!.includes(FIRST_REPLY),
    "the pane connects to the chat",
  );
}

/// The chat view is built again: the Harnesses page opens in its place and closes.
async function rebuildChatView() {
  const { openHarnessesPage } = await import("../src/agent-session/acpmux/harnesses/harnessesPage");
  await step(() => void openHarnessesPage());
  await until(() => host().querySelector(".acpmux-harnesses-close") !== null, "the Harnesses page opens");
  expect(promptField(), "the chat's composer is gone under the page").toBeUndefined();
  await step(() => host().querySelector<HTMLButtonElement>(".acpmux-harnesses-close")!.click());
  await until(() => promptField() !== undefined, "the chat view and its composer are back");
  for (let pass = 0; pass < 20; pass += 1) await tick();
}

/// The globals the host's relaunch copy script sets (chatSnapshot/restoredDraft.ts).
const RESTORED_CHAT = "__cmuxRestoredChat";
const RESTORED_DRAFT = "__cmuxRestoredDraft";

const PROMPT = "Now add a test for the retry path";
const CLOUD = { hostKind: "cloud", host: "cloud-chats-11", peer: "cloud-chats-11", cwd: "/root/project" };

// `unread`: acpmux's draft read fails, as a Cloud chat's does while its machine does not answer. An
// answered read puts acpmux's own (empty) draft in a composer drawn again, which hid the stale prompt.
const CASES = [
  { name: "Cloud chat, draft the host seeded", variant: CLOUD, seeded: true, copy: false, unread: false },
  {
    name: "Cloud chat, draft the host seeded, draft read unanswered",
    variant: CLOUD,
    seeded: true,
    copy: false,
    unread: true,
  },
  {
    name: "local chat, draft the host seeded, draft read unanswered",
    variant: {},
    seeded: true,
    copy: false,
    unread: true,
  },
  {
    name: "Cloud chat, relaunch copy's prompt, draft read unanswered",
    variant: CLOUD,
    seeded: false,
    copy: true,
    unread: true,
  },
  { name: "local chat, relaunch copy's prompt", variant: {}, seeded: false, copy: true, unread: false },
] as const;

for (const { name, variant, seeded, copy, unread } of CASES)
  test(`${name}: once sent, the prompt never comes back into the composer`, async () => {
    Daemon.variant = variant;
    if (seeded) Daemon.seed = PROMPT;
    Daemon.draftReadFails = unread;
    if (copy) Object.assign(dom.window, { [RESTORED_CHAT]: CHAT, [RESTORED_DRAFT]: PROMPT });
    await mount();
    await until(() => composerText() === PROMPT, "the composer opens with the prompt");
    // Not sent, the prompt it opened with stays through a rebuild of the chat view.
    if (seeded) {
      await rebuildChatView();
      expect(composerText(), "an unsent prompt survives the chat view's rebuild").toBe(PROMPT);
    }
    await until(
      () => host().querySelector("button.acpmux-send.acpmux-send-ready:not(.acpmux-cancel)") !== null,
      "Send is ready",
    );

    await step(() =>
      editable()!.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }),
      ),
    );
    await until(() => Daemon.prompts.length === 1, "the prompt reaches acpmux");
    expect(Daemon.prompts[0]!.text).toBe(PROMPT);
    expect(composerText(), "the sent prompt leaves the composer").toBe("");
    await until(() => host().textContent!.includes("Reply 1."), "the agent runs the prompt");

    await rebuildChatView();
    expect({ composer: composerText(), prompts: Daemon.prompts.length }).toEqual({ composer: "", prompts: 1 });
  });
