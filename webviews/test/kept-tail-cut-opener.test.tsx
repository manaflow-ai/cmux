// l10n-allow-file: test fixture prompts and replies, not shipped UI.
//
// A chat reopened after a reload draws the tail its page handed the host (tailCache.ts). That tail
// starts with the prompt of the turn its first record is in (`turnOpener`), so a tail cut inside a
// turn draws under its own prompt. The host hand-over cuts the tail a second time, to its byte bound
// (`hostTailOf`), and it kept the opener of the turn the uncut tail started in: the reloaded chat drew
// an older turn's prompt directly above the rows of a later turn. A reader who had rested on that
// prompt (the top of what the pane had read, where a wheel up stops) had a place whose row the tail
// held, so the chat reopened "at the place": that prompt, with a reply several turns later under it.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
// Pierre's registered elements read their own DOM constructors at import time.
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 600;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ChatTimeline } = await import("../src/agent-session/acpmux/timeline/ChatTimeline");
const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { hostTailOf, unpackStreamed } = await import("../src/agent-session/acpmux/tailCache");
type EventRecord = import("../src/agent-session/acpmux/direct").EventRecord;
type KeptTail = import("../src/agent-session/acpmux/tailCache").KeptTail;

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const START = Date.UTC(2026, 11, 4, 9, 0, 0);
const CHAT = "0190a000-0000-7000-8000-00000000cc07";
const TURNS = 12;
const HOST_BOUND = 256 * 1024;

const record = (seq: number, dir: string, kind: string, msg: Record<string, unknown>) =>
  ({ sessionId: CHAT, seq, at: START + seq * 1000, dir, kind, msg }) as EventRecord;
const prompt = (seq: number, turn: number, text = `Question ${turn}`) =>
  record(seq, "mux", "user_message", { text, promptId: `p-${turn}`, turnId: `t-${turn}` });
const reply = (seq: number, turn: number, part: string, chars: number) =>
  record(seq, "in", "agent_message_chunk", {
    method: "session/update",
    params: {
      sessionId: CHAT,
      update: {
        sessionUpdate: "agent_message_chunk",
        messageId: `m-${turn}-${part}`,
        content: { type: "text", text: `Answer ${turn} ${part}. ${"word ".repeat(chars / 5)}` },
      },
    },
  });
/// Turn `n` (from 1) starts at seq `4n - 3`: its prompt, a first reply, a steer read into the turn
/// (a `user_message` that opens no turn), and the reply after it.
const promptSeq = (turn: number) => 4 * turn - 3;
const turnOf = (seq: number) => Math.ceil(seq / 4);
const opensTurn = (event: EventRecord) =>
  event.dir === "mux" && event.kind === "user_message" && event.msg.steer !== true;
function log(first: number, second: number, firstPrompt?: string): EventRecord[] {
  const out: EventRecord[] = [];
  for (let turn = 1; turn <= TURNS; turn += 1) {
    const seq = promptSeq(turn);
    out.push(
      prompt(seq, turn, turn === 2 ? firstPrompt : undefined),
      reply(seq + 1, turn, "first", first),
      record(seq + 2, "mux", "user_message", { text: `Also ${turn}`, steer: true, turnId: `t-${turn}` }),
      reply(seq + 3, turn, "second", second),
    );
  }
  return out;
}
const SUMMARY = { sessionId: CHAT, cwd: "/home/dev/project", title: "Long chat", status: "idle", createdAt: START };

/// What a page that read back to turn 2's first reply keeps (direct.ts `currentTail`): its records
/// from there, under the prompt of the turn they start in.
function pageTail(events: EventRecord[]): KeptTail {
  const from = promptSeq(2) + 1;
  return {
    events: events.filter((event) => event.seq >= from),
    summary: SUMMARY,
    turnOpener: events.find((event) => event.seq === promptSeq(2)),
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  };
}

/// The tail as the next document reads it from the host: bounded, then through JSON.
function hostTail(events: EventRecord[]): KeptTail {
  const bounded = hostTailOf(pageTail(events));
  expect(bounded).toBeDefined();
  expect(JSON.stringify(bounded).length).toBeLessThanOrEqual(HOST_BOUND);
  const read = JSON.parse(JSON.stringify(bounded)) as KeptTail;
  return { ...read, events: unpackStreamed(read.events) };
}

/// Where the host's byte bound cuts the chat: on a turn's prompt (replies of one size, so the first
/// record that does not fit is a turn's last reply), or inside a turn, at its steer (a first reply
/// too large to fit under the turn's second).
const CUTS = [
  { name: "on a prompt", events: log(20 * 1024, 20 * 1024), onPrompt: true },
  { name: "inside a turn", events: log(50 * 1024, 20 * 1024), onPrompt: false },
];

for (const cut of CUTS) {
  test(`a tail the host's bound cuts ${cut.name} names the prompt of the turn it now starts in`, () => {
    const tail = hostTail(cut.events);
    const first = tail.events[0]!;
    // The bound cut it: it starts in a later turn than the page's tail did.
    expect(turnOf(first.seq)).toBeGreaterThan(2);
    expect(opensTurn(first)).toBe(cut.onPrompt);
    // A tail that starts on a prompt needs none; one that starts inside a turn names that turn's.
    expect(tail.turnOpener?.seq).toBe(cut.onPrompt ? undefined : promptSeq(turnOf(first.seq)));
  });

  test(`a reloaded chat draws a tail cut ${cut.name} under that turn's prompt, not an older turn's`, () => {
    const tail = hostTail(cut.events);
    const snapshot = AcpmuxDirectClient.retainedSnapshot(CHAT, tail);
    const prompts = (snapshot?.rows ?? []).filter((row) => row.kind === "user" && !row.steer).map((row) => row.id);
    expect(prompts).not.toContain(`user-${promptSeq(2)}`);
    expect(prompts[0]).toBe(`user-${promptSeq(turnOf(tail.events[0]!.seq))}`);
  });

  test(`a place on a prompt older than a tail cut ${cut.name} does not reopen the chat on a later turn`, async () => {
    const snapshot = AcpmuxDirectClient.retainedSnapshot(CHAT, hostTail(cut.events));
    const rows = turnView(snapshot!.rows, new Set());
    const root = createRoot(dom.window.document.getElementById("root")!);
    try {
      // The reader rested on turn 2's prompt, the top of what the page had read, before the reload.
      await act(async () =>
        root.render(
          <ChatTimeline
            rows={rows}
            openAt={{ rowId: `user-${promptSeq(2)}`, offset: 12 }}
            onToggleActivity={() => {}}
            expanded={new Set()}
          />,
        ),
      );
      const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
      // Its row is older than the tail, so the chat opens at its latest message (cx-odzaz): never at
      // the tail's top, 12 px into that prompt drawn over another turn's rows.
      expect(scrollerEnd(scroller)).toBeGreaterThan(VIEWPORT);
      expect(scroller.scrollTop).toBe(scrollerEnd(scroller));
      expect(rows.some((row) => row.id === `user-${promptSeq(2)}`)).toBe(false);
    } finally {
      await act(async () => root.unmount());
    }
  });
}

test("a tail the bound does not cut keeps the prompt its page drew it under", () => {
  const events = log(1024, 1024);
  const tail = hostTail(events);
  expect(tail.events[0]!.seq).toBe(promptSeq(2) + 1);
  expect(tail.turnOpener).toEqual(events.find((event) => event.seq === promptSeq(2)));
});

test("a prompt too large to hand over beside its turn starts the tail at the next turn", () => {
  // Turn 2's prompt alone is past the bound: its turn's records go, and the tail needs no opener.
  const tail = hostTail(log(1024, 1024, "pasted ".repeat(HOST_BOUND / 7)));
  expect(tail.events[0]!.seq).toBe(promptSeq(3));
  expect(tail.turnOpener).toBeUndefined();
});

test("the newest turn's prompt too large to hand over leaves its newest records, with no opener", () => {
  // One turn whose prompt alone is past the bound: no later turn can start the tail. The records go
  // over with no prompt to draw them under, and the host keeps a copy of the chat.
  const seq = promptSeq(1);
  const events = [
    prompt(seq, 1, "pasted ".repeat(HOST_BOUND / 7)),
    reply(seq + 1, 1, "first", 1024),
    reply(seq + 3, 1, "second", 1024),
  ];
  const tail = hostTailOf({
    events: events.slice(1),
    summary: SUMMARY,
    turnOpener: events[0],
    historyExhausted: false,
    queue: [],
    configSeq: 0,
    usageFromSeq: 0,
  });
  expect(tail?.events.map((event) => event.seq)).toEqual([seq + 1, seq + 3]);
  expect(tail?.turnOpener).toBeUndefined();
  expect(JSON.stringify(tail).length).toBeLessThanOrEqual(HOST_BOUND);
});
