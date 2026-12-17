// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Regressions in VirtualTranscript and AcpmuxDirectClient:
// - Slow trackpad scroll-up with horizontal drift (deltaX != 0, deltaY = 0) or >200 ms pauses
//   between -2 px steps must still release follow instead of ratcheting and snapping back.
// - Gentle scroll-up steps whose wheel comes after their scroll event release follow (#85425), while a
//   shrink clamp at the end just after a wheel down does not.
// - Alternating tiny settle nudges (-2, +2, -1, +3) at the end still stay followed.
// - A 1-turn short chat with canLoadOlder=true from pre-turn metadata (all promptCount turns already
//   loaded) opens from the top, not the foot; and a foot-anchored short chat never locks scrolling
//   via roomAbove()/inRoom().
// - A chat whose rows arrive after sessionId ([] -> [turns]) projects to the latest row on its first
//   render instead of mounting top rows and remounting.
// - A fresh chat's first send holds the attach snapshot until its prompt row is placed (no blank
//   attached frame between session/new + attach and the optimistic bubble).
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { settleReact } from "./support/domTeardown";
import { installJsdomScroller, scrollerEnd } from "./support/jsdomScroller";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
dom.window.document.documentElement.dataset.agentMotion = "off";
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
  // The transcript reads which list draws it from here (list/listFlag.ts).
  localStorage: dom.window.localStorage,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const VIEWPORT = 700;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
const { forgetOpenHolds } = await import("../src/agent-session/acpmux/transcript/openHold");
const LIST_FLAG = "cmux.acpmux.anchoredList";

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const row = (id: string, kind: AcpmuxRow["kind"], text?: string, extra: Record<string, unknown> = {}): AcpmuxRow => ({
  id,
  kind,
  text,
  version: 1,
  at: 1,
  ...extra,
});
const longTurns = Array.from({ length: 24 }, (_, index) => [
  row(`t${index}-user`, "user", `Question ${index}`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  row(`t${index}-end`, "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
]).flat();
const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));

test("slow trackpad scroll-up with horizontal drift releases follow and stays parked while streaming", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const changes: boolean[] = [];
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="scroll-drift"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end0 = scrollerEnd(scroller);
    await act(async () => {
      for (let step = 0; step < 5; step += 1) {
        scroller.dispatchEvent(
          new dom.window.WheelEvent("wheel", { deltaY: -2, deltaX: 0, deltaMode: 0, bubbles: true }),
        );
        scroller.scrollTop = Math.max(0, scroller.scrollTop - 2);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
        scroller.dispatchEvent(
          new dom.window.WheelEvent("wheel", { deltaY: 0, deltaX: 1, deltaMode: 0, bubbles: true }),
        );
      }
      await nextFrame();
    });
    expect(changes.at(-1)).toBe(false);
    const parkedAt = scroller.scrollTop;
    expect(parkedAt).toBe(end0 - 10);
    const streaming = turnView(
      [
        ...longTurns,
        row("stream", "assistant", "Streamed line 1\n\nStreamed line 2\n\nStreamed line 3", { streaming: true }),
      ],
      new Set(),
    );
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="scroll-drift"
          rows={streaming}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    expect(changes.at(-1)).toBe(false);
    expect(scroller.scrollTop).toBe(parkedAt);
  } finally {
    await act(async () => root.unmount());
  }
});

test("slow trackpad scroll-up with >200 ms pauses releases follow instead of ratcheting", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const changes: boolean[] = [];
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="scroll-slow"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end0 = scrollerEnd(scroller);
    for (let step = 0; step < 3; step += 1) {
      await act(async () => {
        scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -2, deltaMode: 0, bubbles: true }));
        scroller.scrollTop = Math.max(0, scroller.scrollTop - 2);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      // fixed-wait: real >200 ms pause crosses the end-nudge window between slow trackpad steps.
      if (step < 2) await act(async () => new Promise((resolve) => setTimeout(resolve, 220)));
    }
    expect(changes.at(-1)).toBe(false);
    expect(scroller.scrollTop).toBe(end0 - 6);
  } finally {
    await act(async () => root.unmount());
  }
});

// #85425 ("sometimes i scroll and it doesnt let me go up unless i scroll very hard"): WebKit scrolls a
// passive-wheel scroller on its scrolling thread and can hand the page the scroll before its wheel. Gentle
// scroll steps whose wheel has not arrived yet still let go of the latest row once they pass the deadband,
// instead of staying followed under the 64 px end band until a streamed commit pins them back.
test("gentle scroll-up steps whose wheel comes late release follow", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const changes: boolean[] = [];
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="scroll-before-wheel"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end0 = scrollerEnd(scroller);
    for (let step = 0; step < 3; step += 1) {
      await act(async () => {
        scroller.scrollTop = Math.max(0, scroller.scrollTop - 2);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
        await nextFrame();
      });
    }
    expect(changes.at(-1)).toBe(false);
    expect(scroller.scrollTop).toBe(end0 - 6);
  } finally {
    await act(async () => root.unmount());
  }
});

// #85425, #86064 ("it snaps back while I scroll up; a very fast scroll gets out"): a slow scroll up while the agent
// streams, a chunk landing between steps, the scroll's wheel not yet seen. Each step must stay where the reader put it:
// on the old list the step stayed followed and the chunk's commit pinned it back to the end, every step.
test("a slow scroll up while the reply streams stays where the reader puts it", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const changes: boolean[] = [];
  const render = (text: string) =>
    root.render(
      <VirtualTranscript
        sessionId="slow-scroll-streaming"
        rows={turnView([...longTurns, row("stream", "assistant", text, { streaming: true })], new Set())}
        onToggleActivity={() => {}}
        expanded={new Set()}
        onFollowingChange={(following) => changes.push(following)}
      />,
    );
  try {
    let text = "Streaming";
    await act(async () => {
      render(text);
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const tops: number[] = [];
    for (let step = 0; step < 6; step += 1) {
      await act(async () => {
        scroller.scrollTop = Math.max(0, scroller.scrollTop - 3);
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      const placed = scroller.scrollTop;
      text += `\n\nStreamed paragraph ${step}`;
      await act(async () => {
        render(text);
        await nextFrame();
      });
      tops.push(placed - scroller.scrollTop);
    }
    expect(changes.at(-1)).toBe(false);
    // From the step that let go on, no chunk moves the view: the reader's place is kept to the pixel.
    expect(tops.slice(2)).toEqual([0, 0, 0, 0]);
    expect(scroller.scrollHeight - scroller.clientHeight - scroller.scrollTop).toBeGreaterThan(9);
  } finally {
    await act(async () => root.unmount());
  }
});

// The other side of #85425: content shrinking under a followed view at its end clamps the offset up to the new
// end. Just after the reader's own input (a wheel down at the end), that clamp is no reader move: follow stays.
test("a shrink clamp at the end just after a wheel down stays followed", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const changes: boolean[] = [];
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="shrink-clamp"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const spacer = scroller.querySelector<HTMLElement>(":scope > .acpmux-spacer")!;
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 3, deltaMode: 0, bubbles: true }));
      // A row at the bottom shrinks by 6 px: the browser clamps the offset to the new end.
      spacer.style.height = `${parseFloat(spacer.style.height) - 6}px`;
      scroller.scrollTop = scrollerEnd(scroller);
      scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(changes.includes(false)).toBe(false);
  } finally {
    await act(async () => root.unmount());
  }
});

test("alternating trackpad settle nudges at the end stay followed", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const changes: boolean[] = [];
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="scroll-nudge"
          rows={rows}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onFollowingChange={(following) => changes.push(following)}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end = scrollerEnd(scroller);
    await act(async () => {
      for (const dy of [-2, 2, -1, 3, -1, 1]) {
        scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: dy, deltaMode: 0, bubbles: true }));
        scroller.scrollTop = Math.max(0, Math.min(end, scroller.scrollTop + dy));
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      }
      await nextFrame();
    });
    expect(changes.includes(false)).toBe(false);
  } finally {
    await act(async () => root.unmount());
  }
});

// Each list by name: where a short chat opens is the same in both, the foot-anchored chat's scroll range is not.
// `streams` on the anchored list's case: until that list is the default, it draws only a live chat's transcript.
const SHORT_OPENS =
  "brand-new, 1-turn, and cut 2-turn short chats open from the top, while a foot-anchored chat still scrolls (%s list)";
test.each(["shipped", "anchored"] as const)(SHORT_OPENS, async (list) => {
  dom.window.localStorage.setItem(LIST_FLAG, list === "anchored" ? "1" : "0");
  // Where a chat rests is remembered by its id for the page: the other list's run is not this one's.
  forgetOpenHolds();
  const root = createRoot(dom.window.document.getElementById("root")!);
  const shortRows = turnView(
    [
      row("u1", "user", "1+1"),
      row("a1", "assistant", "1 + 1 = 2."),
      row("s1", "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
    ],
    new Set(),
  );
  const twoShortTurns = turnView(
    [
      row("u0", "user", "Read api/limits.ts"),
      row("a0", "assistant", "It caps each total."),
      row("s0", "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
      row("u1", "user", "1+1"),
      row("a1", "assistant", "1 + 1 = 2."),
      row("s1", "turnSummary", undefined, { status: "completed", durationMs: 1_000 }),
    ],
    new Set(),
  );
  const dock = dom.window.document.createElement("div");
  Object.defineProperty(dock, "offsetHeight", { configurable: true, get: () => 130 });
  Object.defineProperty(dock, "getBoundingClientRect", {
    configurable: true,
    value: () => ({ height: 130, top: 570, bottom: 700, left: 0, right: 760, width: 760 }),
  });
  try {
    // Baseline 1-turn chat with canLoadOlder=false gives the exact top-anchored row offset (includes top inset padding).
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="one-turn-baseline"
          rows={shortRows}
          canLoadOlder={false}
          promptCount={1}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    const baselineTop = Number.parseFloat(
      dom.window.document.querySelector<HTMLElement>('[data-row-id="u1"]')!.style.top || "0",
    );
    expect(baselineTop).toBeLessThan(100);

    // 1-turn local/cloud chat: canLoadOlder=true from >16KB pre-turn metadata, with noOlderTurns=true (even when
    // promptCount is undefined after promptIndex completes or in v2 store mode) -> top immediately, never held.
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="one-turn-local-or-cloud"
          rows={shortRows}
          canLoadOlder
          noOlderTurns
          promptCount={undefined}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    expect(scroller.hasAttribute("data-open-hold")).toBe(false);
    expect(
      Number.parseFloat(dom.window.document.querySelector<HTMLElement>('[data-row-id="u1"]')!.style.top || "0"),
    ).toBe(baselineTop);

    // Cut 2-turn short chat (local or cloud): holds briefly while older turn loads, then reveals once at the TOP
    // instead of staying pinned at the bottom with a large blank band above it.
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="two-turn-cut"
          rows={shortRows}
          canLoadOlder
          promptCount={2}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    expect(scroller.hasAttribute("data-open-hold")).toBe(true);
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="two-turn-cut"
          rows={twoShortTurns}
          canLoadOlder={false}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    expect(scroller.hasAttribute("data-open-hold")).toBe(false);
    expect(
      Number.parseFloat(dom.window.document.querySelector<HTMLElement>('[data-row-id="u0"]')!.style.top || "0"),
    ).toBe(baselineTop);

    // Long chat whose first page is short (80 turns, promptCount=80) or a running short page: never holds,
    // sits at the foot, and roomAbove()/inRoom() never lock scrolling.
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="running-cut"
          rows={shortRows}
          working
          canLoadOlder
          promptCount={2}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    expect(scroller.hasAttribute("data-open-hold")).toBe(false);
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams={list === "anchored"}
          sessionId="running-cut"
          rows={shortRows}
          working={false}
          canLoadOlder={false}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    const end = scrollerEnd(scroller);
    // The shipped list's content is the view plus the room under the rows, so the chat scrolls by that
    // room. The anchored list's is the view: its rows rest at the foot with nothing to scroll.
    if (list === "shipped") expect(end).toBeGreaterThan(0);
    else {
      expect(end).toBe(0);
      expect(
        Number.parseFloat(dom.window.document.querySelector<HTMLElement>('[data-row-id="u1"]')!.style.top || "0"),
      ).toBeGreaterThan(baselineTop);
    }
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, deltaMode: 0, bubbles: true }));
      scroller.scrollTop = Math.max(0, end - 40);
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      await nextFrame();
    });
    expect(scroller.scrollTop).toBe(Math.max(0, end - 40));
  } finally {
    await act(async () => root.unmount());
    dom.window.localStorage.removeItem(LIST_FLAG);
  }
});

test("rows arriving for an already-selected session project to the latest row on the first render", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const rows = turnView(longTurns, new Set());
  const renderedIds: string[] = [];
  const TrackingRow = ({ row: item }: { row: AcpmuxRow }) => {
    renderedIds.push(item.id);
    return <div>{item.text}</div>;
  };
  const registry = { user: TrackingRow, assistant: TrackingRow, turnSummary: TrackingRow } as never;
  try {
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="cold-same-session"
          rows={[]}
          registry={registry}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    });
    renderedIds.length = 0;
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="cold-same-session"
          rows={rows}
          registry={registry}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
    });
    expect(renderedIds).not.toContain("t0-user");
    expect(renderedIds).toContain("t23-answer");
  } finally {
    await act(async () => root.unmount());
  }
});

test("a fresh chat send never emits an empty attached snapshot between select and the optimistic prompt row", async () => {
  const SESSION = "0190a000-0000-7000-8000-000000000909";
  const START = Date.UTC(2026, 11, 1, 9, 0, 0);
  const summary = {
    sessionId: SESSION,
    cwd: "/workspace",
    title: "New chat",
    harness: "claude",
    family: "claude",
    model: "claude-opus-5-5",
    status: "idle",
    turnCount: 0,
    createdAt: START,
    updatedAt: START,
    lastSeq: 0,
  };
  let socket: any;
  let releaseHandoff: (() => void) | undefined;
  let resolveHandoffRequested!: () => void;
  const handoffRequested = new Promise<void>((resolve) => {
    resolveHandoffRequested = resolve;
  });
  const open = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const msg = JSON.parse(raw);
        if (msg.id === undefined) return;
        const reply = (result: unknown) =>
          socket.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) });
        if (msg.method === "initialize")
          return queueMicrotask(() =>
            reply({
              protocolVersion: 1,
              _meta: {
                acpmux: {
                  origin: "local",
                  extensions: [],
                  operations: [
                    "_acpmux/handoff_prepare",
                    "_acpmux/handoff_get",
                    "_acpmux/handoff_draft",
                    "_acpmux/handoff_start",
                    "_acpmux/handoff_discard",
                  ],
                },
              },
            }),
          );
        if (msg.method === "_acpmux/watch") return queueMicrotask(() => reply({ sessions: [] }));
        if (msg.method === "session/new") return queueMicrotask(() => reply({ sessionId: SESSION }));
        if (msg.method === "_acpmux/attach")
          return queueMicrotask(() => reply({ session: summary, lastSeq: 0, events: [], hasMore: false }));
        if (msg.method === "_acpmux/handoff_get") {
          releaseHandoff = () => reply({ record: null });
          resolveHandoffRequested();
          return;
        }
        if (msg.method === "session/prompt") return queueMicrotask(() => reply({ stopReason: "end_turn" }));
        queueMicrotask(() => reply(null));
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  const snapshots: AcpmuxSnapshot[] = [];
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1:1/",
      token: "t",
      newSession: true,
    } as any,
    (snap) => snapshots.push(snap),
    undefined,
    open,
  );
  try {
    await nextFrame();
    const sent = client.send("hello world");
    await handoffRequested;
    await nextFrame();
    releaseHandoff?.();
    await sent;
    const forNewSession = snapshots.filter((snap) => snap.sessionId === SESSION);
    expect(forNewSession.length).toBeGreaterThan(0);
    expect(forNewSession.some((snap) => snap.rows.length === 0)).toBe(false);
    expect(forNewSession[0]!.rows[0]?.text).toBe("hello world");
  } finally {
    client.close();
  }
});

test("direct client marks noOlderTurns on brand-new and 1-turn local chats even when pre-turn metadata sets hasMore", async () => {
  const SESSION = "local-one-turn";
  const now = Date.now();
  const summary = {
    sessionId: SESSION,
    cwd: "/tmp/demo",
    harness: "claude",
    status: "idle",
    turnCount: 1,
    createdAt: now,
    updatedAt: now,
    lastSeq: 6,
  };
  let resolvePromptIndex!: () => void;
  const promptIndexDone = new Promise<void>((resolve) => {
    resolvePromptIndex = resolve;
  });
  const open = () => {
    const socket: any = {
      readyState: 1,
      onopen: null,
      onmessage: null,
      onclose: null,
      onerror: null,
      send(raw: string) {
        const msg = JSON.parse(raw);
        if (msg.id === undefined) return;
        const reply = (result: unknown) =>
          socket.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) });
        if (msg.method === "initialize")
          return queueMicrotask(() =>
            reply({
              protocolVersion: 1,
              _meta: { acpmux: { origin: "local", extensions: [], operations: [] } },
            }),
          );
        if (msg.method === "_acpmux/watch") return queueMicrotask(() => reply({ sessions: [summary] }));
        if (msg.method === "_acpmux/attach")
          return queueMicrotask(() =>
            reply({
              session: summary,
              lastSeq: 6,
              hasMore: true,
              turnOpener: null,
              events: [
                { sessionId: SESSION, seq: 4, at: now, dir: "mux", kind: "user_message", msg: { text: "1+1" } },
                {
                  sessionId: SESSION,
                  seq: 5,
                  at: now + 1,
                  dir: "in",
                  kind: "agent_message_chunk",
                  msg: {
                    method: "session/update",
                    params: {
                      sessionId: SESSION,
                      update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "2" } },
                    },
                  },
                },
                {
                  sessionId: SESSION,
                  seq: 6,
                  at: now + 2,
                  dir: "mux",
                  kind: "turn_result",
                  msg: { status: "completed" },
                },
              ],
            }),
          );
        if (msg.method === "_acpmux/events" && msg.params?.promptIndex === true) {
          queueMicrotask(() => {
            reply({ events: [], hasMore: false, lastSeq: 6 });
            resolvePromptIndex();
          });
          return;
        }
        queueMicrotask(() => reply(null));
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  const snapshots: AcpmuxSnapshot[] = [];
  const client = await AcpmuxDirectClient.connect(
    {
      protocolVersion: 1,
      transport: "acpmux-websocket",
      endpoint: "ws://127.0.0.1:1/",
      token: "t",
      sessionId: SESSION,
    } as any,
    (snap) => snapshots.push(snap),
    undefined,
    open,
  );
  try {
    await promptIndexDone;
    await nextFrame();
    const withRows = snapshots.filter((snap) => snap.sessionId === SESSION && snap.rows.length > 0);
    expect(withRows.length).toBeGreaterThan(0);
    // Both before and after promptIndex finishes (when promptCount drops to undefined), noOlderTurns stays true
    // even while canLoadOlder is true from seq 1..3 pre-turn metadata.
    for (const snap of withRows) {
      if (snap.canLoadOlder) expect(snap.noOlderTurns).toBe(true);
    }
    expect(withRows.at(-1)!.promptCount).toBeUndefined();
    expect(withRows.at(-1)!.canLoadOlder).toBe(true);
    expect(withRows.at(-1)!.noOlderTurns).toBe(true);
  } finally {
    client.close();
  }
});
