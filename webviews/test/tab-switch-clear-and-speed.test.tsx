// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Regression tests for rapid tab switching (Wave 29F):
// 1. No `frameKey` / `itemSizeCache` height collision or overlapping row bounding boxes across
//    `undefined -> A -> undefined -> B` switches with shared row ids.
// 2. Switching `A -> empty/loading B -> A` resets `positionedSession` and repositions A cleanly
//    to the bottom instead of sticking at clamped `scrollTop = 0`.
// 3. Commit 2 newly-revealed rows whose measured height exceeds their rough estimate are settled
//    synchronously before paint with zero vertical row overlap.
// 4. Rapid `AcpmuxDirectClient` switches (`A -> B -> C -> D -> A`) cancel superseded switch waits
//    immediately, race live `early` attach past slow host-tail / read-ahead waits, gate abandoned
//    `restoreUnsentPrompts` IPCs, and never leak stale session rows.
// 5. `paneSnapshot` `chat.select` clears stale `<cmux-chat-snapshot>` and `#nt-boot` overlays
//    synchronously on session switch.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { SNAPSHOT_HOST_TAG } from "../src/agent-session/acpmux/chatSnapshot/shared";
import { teardownDom } from "./support/domTeardown";

const VIEW = 400;
const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  location: dom.window.location,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  Range: dom.window.Range,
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
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window)) {
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|CustomEvent)/.test(key) && !(key in scope)) {
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
  }
}
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

dom.window.document.documentElement.dataset.agentMotion = "off";
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
const spacerOf = (node: HTMLElement) => px(node.querySelector<HTMLElement>(".acpmux-spacer")?.style.height);

let rowHeightResolver: (node: HTMLElement) => number = () => 56;

Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? VIEW : 10_000;
  },
});
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? Math.max(VIEW, Math.round(spacerOf(this))) : 0;
  },
});
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    const max = Math.max(0, this.scrollHeight - this.clientHeight);
    const stored = offsets.get(this) ?? 0;
    if (stored > max) {
      offsets.set(this, max);
      return max;
    }
    return stored;
  },
  set(this: HTMLElement, value: number) {
    const max = Math.max(0, this.scrollHeight - this.clientHeight);
    offsets.set(this, Math.max(0, Math.min(max, Math.round(value))));
  },
});
proto.getBoundingClientRect = function (this: HTMLElement) {
  if (isScroller(this)) {
    return { x: 0, y: 0, top: 0, left: 0, right: 760, bottom: VIEW, width: 760, height: VIEW, toJSON: () => ({}) };
  }
  if (this.classList.contains("acpmux-row")) {
    const h = rowHeightResolver(this);
    const top = px(this.style.top) + px(this.style.marginTop);
    return { x: 0, y: top, top, left: 0, right: 760, bottom: top + h, width: 760, height: h, toJSON: () => ({}) };
  }
  return { x: 0, y: 0, top: 0, left: 0, right: 760, bottom: 0, width: 760, height: 0, toJSON: () => ({}) };
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/VirtualTranscript");
const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
const { MockAcpmuxSocket, mockHost } = await import("../src/agent-session/acpmux/mock");
const { newSessionSummary } = await import("../src/agent-session/acpmux/mockFixture");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function makeRows(prefix: string, count: number, idPrefix = "row"): AcpmuxRow[] {
  const out: AcpmuxRow[] = [];
  for (let i = 0; i < count; i += 1) {
    out.push({
      id: `${idPrefix}-${i + 1}`,
      version: 1,
      at: 1_700_000_000_000 + i * 1_000,
      seq: i + 1,
      kind: i % 2 === 0 ? "user" : "assistant",
      text: `${prefix} message ${i + 1}`,
    });
  }
  return out;
}

function assertNoRowOverlap(rootEl: HTMLElement): {
  count: number;
  rows: { index: number; top: number; height: number }[];
} {
  const nodes = [...rootEl.querySelectorAll<HTMLElement>(".acpmux-row")];
  const placed = nodes
    .map((node) => ({
      index: Number(node.getAttribute("data-index")),
      top: px(node.style.top) + px(node.style.marginTop),
      height: rowHeightResolver(node),
    }))
    .sort((a, b) => a.index - b.index);
  for (let i = 0; i + 1 < placed.length; i += 1) {
    const cur = placed[i]!;
    const next = placed[i + 1]!;
    expect(cur.top + cur.height).toBeLessThanOrEqual(next.top + 1);
  }
  return { count: placed.length, rows: placed };
}

describe("TanStackTranscript rapid tab switch clearing and non-overlap", () => {
  test("never collides frameKey/itemSizeCache heights across empty -> A -> empty -> B with shared row ids", async () => {
    const container = dom.window.document.getElementById("root")!;
    container.innerHTML = "";
    const root = createRoot(container);
    const rowsA = makeRows("ChatA", 8, "shared");
    const rowsB = makeRows("ChatB", 8, "shared");
    rowHeightResolver = (node) => {
      const txt = node.textContent ?? "";
      if (txt.includes("ChatB")) return 180;
      return 32;
    };

    try {
      // Start sessionless (like a parked New Tab), then switch to A, then empty, then B.
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId={undefined}
            rows={[]}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-a"
            rows={rowsA}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      expect(container.textContent).toContain("ChatA message 8");
      assertNoRowOverlap(container);

      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId={undefined}
            rows={[]}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-b"
            rows={rowsB}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      expect(container.textContent).toContain("ChatB message 8");
      expect(container.textContent).not.toContain("ChatA");
      const placedB = assertNoRowOverlap(container);
      expect(placedB.count).toBeGreaterThan(0);
      // Every mounted pair in Chat B must reflect B's 180px height, never Chat A's stale 32px cache.
      for (let i = 0; i + 1 < placedB.rows.length; i += 1) {
        const delta = placedB.rows[i + 1]!.top - placedB.rows[i]!.top;
        expect(delta).toBeGreaterThanOrEqual(180);
      }
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("switching A -> empty/loading B -> A resets positionedSession and repositions A to bottom", async () => {
    const container = dom.window.document.getElementById("root")!;
    container.innerHTML = "";
    const root = createRoot(container);
    const rowsA = makeRows("LongChatA", 30, "a");
    rowHeightResolver = () => 60;

    try {
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-a"
            rows={rowsA}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      const scroller = container.querySelector<HTMLElement>(".acpmux-scroll")!;
      const bottomA = scroller.scrollTop;
      expect(bottomA).toBeGreaterThan(500);

      // Switch to an empty/loading session B (collapses spacer height and clamps scrollTop to 0).
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-b"
            rows={[]}
            loading
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      expect(scroller.scrollTop).toBe(0);

      // Switch back to A: must reposition back to A's bottom, never remain stuck at scrollTop=0.
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-a"
            rows={rowsA}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      expect(scroller.scrollTop).toBeGreaterThan(500);
      expect(container.textContent).toContain("LongChatA message 30");
      assertNoRowOverlap(container);
    } finally {
      await act(async () => root.unmount());
    }
  });

  test("Commit 2 newly-revealed tall rows settle synchronously without overlapping beneath rows", async () => {
    const container = dom.window.document.getElementById("root")!;
    container.innerHTML = "";
    const root = createRoot(container);
    // 24 rows: tail rows (19..24) are very short (24px), so Commit 2 reveals rows 12..18 above
    // Commit 1's projectWindow — and rows 12..18 are much taller (220px) than their rough estimate.
    const rowsC = makeRows("MixedChatC", 24, "c");
    rowHeightResolver = (node) => {
      const idx = Number(node.getAttribute("data-index"));
      return idx >= 18 ? 24 : 220;
    };

    try {
      await act(async () => {
        root.render(
          <VirtualTranscript
            sessionId="chat-c"
            rows={rowsC}
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
          />,
        );
      });
      expect(container.textContent).toContain("MixedChatC message 24");
      const placed = assertNoRowOverlap(container);
      expect(placed.count).toBeGreaterThan(0);
    } finally {
      await act(async () => root.unmount());
    }
  });
});

describe("AcpmuxDirectClient rapid multi-tab switch cancellation and speed", () => {
  test("rapid A -> B -> C -> D -> A cancels superseded waits, skips slow host-tail wait when early attach wins, and leaks zero stale rows", async () => {
    const now = Date.now();
    const sessions = ["tab-a", "tab-b", "tab-c", "tab-d"].map((id, i) => ({
      ...newSessionSummary(id, "~/code/cmux", now - i * 1000),
      sessionId: id,
      title: `Title ${id}`,
    }));
    const textFor = (id: string) => `Unique reply for ${id}`;
    const eventsFor = (id: string) => [
      { sessionId: id, seq: 1, at: now, dir: "mux", kind: "user_message", msg: { text: `Prompt ${id}` } },
      {
        sessionId: id,
        seq: 2,
        at: now + 10,
        dir: "in",
        kind: "agent_message_chunk",
        msg: {
          method: "session/update",
          params: {
            sessionId: id,
            update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: textFor(id) } },
          },
        },
      },
      { sessionId: id, seq: 3, at: now + 20, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
    ];

    let unsentReads = 0;
    const origPost = (dom.window as unknown as { webkit?: unknown }).webkit;
    const nativeActions = ((
      dom.window as unknown as { cmuxAcpmuxActions?: Record<string, (p: Record<string, unknown>) => Promise<unknown>> }
    ).cmuxAcpmuxActions ??= {});
    const prevTailGet = nativeActions["chat.tail.get"];
    const prevUnsent = nativeActions["chat.unsent.get"];
    const pendingTailGets: Array<() => void> = [];
    // Hold chat.tail.get open on a deferred promise so fast live `early` attach must beat it.
    nativeActions["chat.tail.get"] = async (params) => {
      if (params.sessionId !== "tab-a") {
        await new Promise<void>((resolve) => pendingTailGets.push(resolve));
      }
      return null;
    };
    nativeActions["chat.unsent.get"] = async () => {
      unsentReads += 1;
      return { prompts: [] };
    };

    const delayedReplies: Array<() => void> = [];
    class RapidSocket extends MockAcpmuxSocket {
      constructor() {
        super(() => Promise.resolve());
        const hooks = this as unknown as {
          answer: (method: string, params: Record<string, unknown>) => Promise<unknown>;
          sessions: Record<string, unknown>[];
        };
        hooks.sessions.splice(0, hooks.sessions.length, ...sessions);
        const orig = hooks.answer.bind(this);
        hooks.answer = async (method, params) => {
          if (method === "_acpmux/attach") {
            const id = String(params.sessionId);
            if (id === "tab-b" || id === "tab-c") {
              // Simulate slow abandoned tabs that only answer later.
              await new Promise<void>((resolve) => delayedReplies.push(resolve));
            }
            const summary = sessions.find((s) => s.sessionId === id) ?? sessions[0]!;
            return { session: summary, lastSeq: 3, events: eventsFor(id) };
          }
          if (method === "_acpmux/events") {
            const id = String(params.sessionId);
            return { events: eventsFor(id), hasMore: false, lastSeq: 3 };
          }
          return orig(method, params);
        };
      }
    }

    let latest: AcpmuxSnapshot | undefined;
    let resolveTabA!: () => void;
    const tabAReady = new Promise<void>((resolve) => {
      resolveTabA = resolve;
    });
    const client = await AcpmuxDirectClient.connect(
      { ...mockHost, sessionId: "tab-a" },
      (snap) => {
        latest = snap;
        if (snap.sessionId === "tab-a") resolveTabA();
      },
      undefined,
      () => new RapidSocket() as unknown as WebSocket,
    );

    try {
      await tabAReady;
      expect(latest?.sessionId).toBe("tab-a");

      const unsentBefore = unsentReads;
      const t0 = performance.now();
      // Rapidly click B -> C -> D without waiting for slow B or C to settle.
      client.preemptSwitch("tab-b");
      const pB = client.select("tab-b");
      client.preemptSwitch("tab-c");
      const pC = client.select("tab-c");
      client.preemptSwitch("tab-d");
      const pD = client.select("tab-d");

      const selectedD = await pD;
      const elapsedD = performance.now() - t0;
      expect(selectedD).toBe("tab-d");
      expect(latest?.sessionId).toBe("tab-d");
      // Early attach for tab-d must NOT stall for unresolved chat.tail.get or the 150ms fallback timer.
      expect(pendingTailGets.length).toBeGreaterThan(0);
      expect(elapsedD).toBeLessThan(100);
      expect(latest?.rows.some((r) => r.text?.includes("Unique reply for tab-d"))).toBe(true);
      expect(latest?.rows.some((r) => r.text?.includes("tab-b") || r.text?.includes("tab-c"))).toBe(false);

      // Flush abandoned slow replies from B and C (and stalled tail reads): they must never overwrite D's rows!
      while (delayedReplies.length > 0) delayedReplies.shift()!();
      while (pendingTailGets.length > 0) pendingTailGets.shift()!();
      await Promise.all([pB, pC]);
      await new Promise<void>((resolve) => queueMicrotask(resolve));
      await new Promise<void>((resolve) => setTimeout(resolve, 0));
      expect(latest?.sessionId).toBe("tab-d");
      expect(latest?.rows.some((r) => r.text?.includes("Unique reply for tab-d"))).toBe(true);
      expect(latest?.rows.some((r) => r.text?.includes("tab-b") || r.text?.includes("tab-c"))).toBe(false);

      // Superseded B and C resetSessionState microtasks were gated off (at most 1 unsent read for D).
      expect(unsentReads - unsentBefore).toBeLessThanOrEqual(1);

      // Switch back to A and verify instant return with clean rows.
      const selectedA = await client.select("tab-a");
      expect(selectedA).toBe("tab-a");
      expect(latest?.sessionId).toBe("tab-a");
      expect(latest?.rows.some((r) => r.text?.includes("Unique reply for tab-a"))).toBe(true);
      expect(latest?.rows.some((r) => r.text?.includes("tab-d"))).toBe(false);
    } finally {
      while (delayedReplies.length > 0) delayedReplies.shift()!();
      while (pendingTailGets.length > 0) pendingTailGets.shift()!();
      client.close();
      if (prevTailGet) nativeActions["chat.tail.get"] = prevTailGet;
      else delete nativeActions["chat.tail.get"];
      if (prevUnsent) nativeActions["chat.unsent.get"] = prevUnsent;
      else delete nativeActions["chat.unsent.get"];
      (dom.window as unknown as { webkit?: unknown }).webkit = origPost;
    }
  });
});

describe("chat snapshot synchronous clear on switch", () => {
  test("removeChatSnapshot removes active snapshot host and restores #root opacity atomically", async () => {
    const { removeChatSnapshot } = await import("../src/agent-session/acpmux/chatSnapshot/live");
    const doc = dom.window.document;
    const root = doc.getElementById("root")!;
    root.style.opacity = "0";
    const host = doc.createElement(SNAPSHOT_HOST_TAG);
    doc.body.appendChild(host);
    expect(doc.querySelector(SNAPSHOT_HOST_TAG)).not.toBeNull();

    const removed = removeChatSnapshot(doc);
    expect(removed).toBe(true);
    expect(doc.querySelector(SNAPSHOT_HOST_TAG)).toBeNull();
    expect(root.style.opacity).toBe("");
  });
});
