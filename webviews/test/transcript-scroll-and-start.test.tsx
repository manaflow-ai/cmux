// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Regressions in VirtualTranscript and AcpmuxDirectClient:
// - Slow trackpad scroll-up with horizontal drift (deltaX != 0, deltaY = 0) or >200 ms pauses
//   between -2 px steps must still release follow instead of ratcheting and snapping back.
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

test("a 1-turn short chat with pre-turn metadata opens from the top, and a foot-anchored short chat still scrolls", async () => {
  const root = createRoot(dom.window.document.getElementById("root")!);
  const shortRows = turnView(
    [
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

    // 1-turn chat: canLoadOlder=true from >16KB pre-turn commands metadata, but promptCount=1 is already loaded.
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="one-turn-cloud"
          rows={shortRows}
          canLoadOlder
          promptCount={1}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    const firstRow = dom.window.document.querySelector<HTMLElement>('[data-row-id="u1"]')!;
    expect(Number.parseFloat(firstRow.style.top || "0")).toBe(baselineTop);
    // Even after promptIndex completes and drops promptCount while canLoadOlder stays true, it stays at the top.
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="one-turn-cloud"
          rows={shortRows}
          canLoadOlder
          promptCount={undefined}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    expect(Number.parseFloat(firstRow.style.top || "0")).toBe(baselineTop);

    // Genuinely cut 2-turn short chat: anchors at foot on frame 1 (no jump when turn 1 loads),
    // and roomAbove()/inRoom() never lock scrolling.
    await act(async () => {
      root.render(
        <VirtualTranscript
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
    await act(async () => {
      root.render(
        <VirtualTranscript
          sessionId="two-turn-cut"
          rows={shortRows}
          canLoadOlder={false}
          dock={dock}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      );
      await nextFrame();
    });
    const scroller = dom.window.document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const end = scrollerEnd(scroller);
    expect(end).toBeGreaterThan(0);
    await act(async () => {
      scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, deltaMode: 0, bubbles: true }));
      scroller.scrollTop = Math.max(0, end - 40);
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      await nextFrame();
    });
    expect(scroller.scrollTop).toBe(Math.max(0, end - 40));
  } finally {
    await act(async () => root.unmount());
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
