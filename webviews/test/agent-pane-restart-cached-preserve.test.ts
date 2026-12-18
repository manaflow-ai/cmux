// Regression tests for preserving cached transcripts across restart/reconnect & multi-chunk replay:
// 1. Overlapping attach with post-tail trailing events + new turn opener must NOT fabricate a gap via
//    `firstTurnOnward` and wipe the rendered cached tail.
// 2. Unsettled contiguous attach (`settled: null`) applies delta incrementally / refolds only the tail
//    while matching a full-replay oracle with 0 teardown frames.
// 3. Restart onto a long mid-turn cut running turn (e.g. "Working for 14m ...") keeps cached rows
//    frozen while staging the cut turn + preceding fill page, then swaps atomically (0 sparse frames).
// 4. Multi-chunk older history replay (`feed(chunk, "older")`) folds incrementally and matches a
//    full-snapshot oracle.
// 5. `chatSnapshot/live.ts` recognizes `WorkingFor` (`data-running-turn`) in `copyShowsRunningTurn()`
//    and holds the cached HTML snapshot while live `#root` has `data-open-hold` or `data-pending-scroll`.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = (["window", "document"] as const).map((key) => [key, key in scope, scope[key]] as const);

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
}, 120_000);
afterAll(async () => {
  await teardownDom(saved, { window: dom.window });
}, 120_000);

function makeTurn(sessionId: string, turnIdx: number, startSeq: number, steps: number, atBase: number) {
  const out: any[] = [];
  let seq = startSeq;
  const turnId = `t-${turnIdx}`;
  out.push({
    sessionId,
    seq: seq++,
    at: atBase,
    dir: "mux",
    kind: "user_message",
    msg: { text: `Prompt ${turnIdx}: inspect module ${turnIdx}` },
  });
  out.push({ sessionId, seq: seq++, at: atBase + 10, dir: "mux", kind: "turn_started", msg: { turnId } });
  for (let s = 0; s < steps; s++) {
    out.push({
      sessionId,
      seq: seq++,
      at: atBase + 20 + s * 5,
      dir: "in",
      kind: "tool_call",
      msg: {
        method: "session/update",
        params: {
          sessionId,
          update: {
            sessionUpdate: "tool_call",
            toolCallId: `tc-${turnIdx}-${s}`,
            kind: "read",
            title: `Read file_${turnIdx}_${s}.ts`,
            status: "completed",
          },
        },
      },
    });
  }
  out.push({
    sessionId,
    seq: seq++,
    at: atBase + 200,
    dir: "in",
    kind: "agent_message_chunk",
    msg: {
      method: "session/update",
      params: {
        sessionId,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId: `m-${turnIdx}`,
          content: { type: "text", text: `Completed analysis for turn ${turnIdx}.` },
        },
      },
    },
  });
  out.push({
    sessionId,
    seq: seq++,
    at: atBase + 300,
    dir: "mux",
    kind: "turn_result",
    msg: { turnId, status: "completed" },
  });
  return { events: out, nextSeq: seq };
}

function rowSignature(rows: readonly any[]): string[] {
  return rows.map((row) => `${row.id}:${row.kind}:${row.text ?? ""}`);
}

test("overlapping attach with post-tail events + new turn opener does not fabricate a false gap and tear down cached rows", async () => {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  const { MockAcpmuxSocket, mockHost } = await import("../src/agent-session/acpmux/mock");
  const { rememberTail } = await import("../src/agent-session/acpmux/tailCache");

  const sid = "false-gap-preserve";
  const allEvents: any[] = [];
  let seq = 1;
  for (let t = 0; t < 40; t++) {
    const built = makeTurn(sid, t, seq, 3, 1_700_000_000_000 + t * 1000);
    allEvents.push(...built.events);
    seq = built.nextSeq;
  }
  // Turn 40: started before restart; cached tail ends mid-turn before its final reply + result.
  const turn40Start = seq;
  allEvents.push({
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_090_000,
    dir: "mux",
    kind: "user_message",
    msg: { text: "Prompt 40: long running turn" },
  });
  allEvents.push({
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_090_010,
    dir: "mux",
    kind: "turn_started",
    msg: { turnId: "t-40" },
  });
  for (let s = 0; s < 120; s++) {
    allEvents.push({
      sessionId: sid,
      seq: seq++,
      at: 1_700_000_090_020 + s * 5,
      dir: "in",
      kind: "tool_call",
      msg: {
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "tool_call",
            toolCallId: `tc-40-${s}`,
            kind: "read",
            title: `Read step_${s}.ts`,
            status: "completed",
          },
        },
      },
    });
  }
  const cachedEvents = [...allEvents];
  // After restart: Turn 40 finishes (2 events past cachedThrough), then Turn 41 starts at cachedThrough + 3!
  allEvents.push({
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_095_000,
    dir: "in",
    kind: "agent_message_chunk",
    msg: {
      method: "session/update",
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: "agent_message_chunk",
          messageId: "m-40",
          content: { type: "text", text: "Turn 40 finished." },
        },
      },
    },
  });
  allEvents.push({
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_095_100,
    dir: "mux",
    kind: "turn_result",
    msg: { turnId: "t-40", status: "completed" },
  });
  const turn41 = makeTurn(sid, 41, seq, 2, 1_700_000_096_000);
  allEvents.push(...turn41.events);
  const lastSeq = turn41.nextSeq - 1;

  // Raw attach page starts inside Turn 40 (well before cachedThrough!) and includes Turn 41 opener.
  // Previously, `firstTurnOnward` trimmed everything before Turn 41's opener (`cachedThrough + 3`),
  // triggering `oldest > keptThrough + 1` and wiping all 40 cached turns!
  const attachEvents = allEvents.filter((event) => event.seq >= turn40Start + 40);

  rememberTail(
    sid,
    {
      events: cachedEvents,
      summary: { sessionId: sid, createdAt: 3000, status: "idle", cwd: "/tmp", title: "False Gap" },
      turnOpener: undefined,
      historyExhausted: true,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    },
    true,
    false,
  );

  let cachedRowCount = 0;
  const seenCounts: number[] = [];
  let finalSnapshot: any;

  class Host extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as any;
      const orig = hooks.answer.bind(this);
      hooks.answer = async (method: string, params: any) => {
        if (method === "_acpmux/sessions") {
          return {
            sessions: [{ sessionId: sid, createdAt: 3000, status: "idle", cwd: "/tmp", title: "False Gap", lastSeq }],
          };
        }
        if (method === "_acpmux/attach" && params.sessionId === sid) {
          return {
            session: { sessionId: sid, createdAt: 3000, status: "idle", cwd: "/tmp", title: "False Gap", lastSeq },
            events: attachEvents,
            hasMore: true,
            lastSeq,
            pageThrough: lastSeq,
            settled: null,
          };
        }
        return orig(method, params);
      };
    }
  }

  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: sid },
    (s: any) => {
      if (s.sessionId !== sid) return;
      if (s.drewKeptTail && cachedRowCount === 0) cachedRowCount = s.rows.length;
      if (cachedRowCount > 0) seenCounts.push(s.rows.length);
      finalSnapshot = s;
    },
    undefined,
    () => new Host() as unknown as WebSocket,
  );
  try {
    expect(cachedRowCount).toBeGreaterThan(100);
    // 0 teardown / empty / shrunk intermediate renders while attach reconciles.
    expect(seenCounts.every((count) => count >= cachedRowCount)).toBe(true);
    // Final transcript preserves Turn 0 through Turn 41 accurately.
    const texts = finalSnapshot.rows.map((r: any) => r.text ?? "").join("\n");
    expect(texts).toContain("Completed analysis for turn 0.");
    expect(texts).toContain("Turn 40 finished.");
    expect(texts).toContain("Completed analysis for turn 41.");

    // Verify exact parity against a full-replay oracle.
    let oracleSnap: any;
    const oracle = AcpmuxDirectClient.fed(sid, (s: any) => {
      oracleSnap = s;
    });
    oracle.feed(allEvents, "snapshot");
    oracle.dispose();
    expect(rowSignature(finalSnapshot.rows)).toEqual(rowSignature(oracleSnap.rows));
  } finally {
    client.close();
  }
});

test("unsettled contiguous attach matches full-replay oracle without tearing down cached rows", async () => {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  const { MockAcpmuxSocket, mockHost } = await import("../src/agent-session/acpmux/mock");
  const { rememberTail } = await import("../src/agent-session/acpmux/tailCache");

  const sid = "unsettled-contiguous-oracle";
  const allEvents: any[] = [];
  let seq = 1;
  for (let t = 0; t < 120; t++) {
    const built = makeTurn(sid, t, seq, 4, 1_700_000_000_000 + t * 1000);
    allEvents.push(...built.events);
    seq = built.nextSeq;
  }
  const cachedEvents = [...allEvents];
  const extra1 = makeTurn(sid, 120, seq, 2, 1_700_000_200_000);
  allEvents.push(...extra1.events);
  const lastSeq = extra1.nextSeq - 1;
  const attachEvents = allEvents.slice(-60);

  rememberTail(
    sid,
    {
      events: cachedEvents,
      summary: { sessionId: sid, createdAt: 4000, status: "idle", cwd: "/tmp", title: "Oracle" },
      turnOpener: undefined,
      historyExhausted: true,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    },
    true,
    false,
  );

  let cachedRefs: Set<any> | undefined;
  let cachedCount = 0;
  const seenCounts: number[] = [];
  let finalSnap: any;

  class Host extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as any;
      const orig = hooks.answer.bind(this);
      hooks.answer = async (method: string, params: any) => {
        if (method === "_acpmux/sessions") {
          return {
            sessions: [{ sessionId: sid, createdAt: 4000, status: "idle", cwd: "/tmp", title: "Oracle", lastSeq }],
          };
        }
        if (method === "_acpmux/attach" && params.sessionId === sid) {
          return {
            session: { sessionId: sid, createdAt: 4000, status: "idle", cwd: "/tmp", title: "Oracle", lastSeq },
            events: attachEvents,
            hasMore: true,
            lastSeq,
            pageThrough: lastSeq,
            settled: null,
          };
        }
        return orig(method, params);
      };
    }
  }

  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: sid },
    (s: any) => {
      if (s.sessionId !== sid) return;
      if (s.drewKeptTail && !cachedRefs) {
        cachedRefs = new Set(s.rows);
        cachedCount = s.rows.length;
      }
      if (cachedCount > 0) seenCounts.push(s.rows.length);
      finalSnap = s;
    },
    undefined,
    () => new Host() as unknown as WebSocket,
  );
  try {
    expect(cachedCount).toBeGreaterThan(400);
    expect(seenCounts.every((n) => n >= cachedCount)).toBe(true);
    // Every cached row keeps its exact object identity across the unsettled attach delta append.
    const reused = finalSnap.rows.filter((row: any) => cachedRefs!.has(row)).length;
    expect(reused).toBe(cachedCount);

    let oracleSnap: any;
    const oracle = AcpmuxDirectClient.fed(sid, (s: any) => {
      oracleSnap = s;
    });
    oracle.feed(allEvents, "snapshot");
    oracle.dispose();
    expect(rowSignature(finalSnap.rows)).toEqual(rowSignature(oracleSnap.rows));
  } finally {
    client.close();
  }
});

test("restart onto a long cut running turn keeps cached rows intact until atomic swap (0 sparse frames)", async () => {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");
  const { MockAcpmuxSocket, mockHost } = await import("../src/agent-session/acpmux/mock");
  const { rememberTail } = await import("../src/agent-session/acpmux/tailCache");

  const sid = "cut-running-turn-atomic";
  const allEvents: any[] = [];
  let seq = 1;
  for (let t = 0; t < 20; t++) {
    const built = makeTurn(sid, t, seq, 3, 1_700_000_000_000 + t * 1000);
    allEvents.push(...built.events);
    seq = built.nextSeq;
  }
  const cachedEvents = [...allEvents];
  const opener = {
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_100_000,
    dir: "mux",
    kind: "user_message",
    msg: { text: "Long working turn started 14 minutes ago" },
  };
  allEvents.push(opener);
  allEvents.push({
    sessionId: sid,
    seq: seq++,
    at: 1_700_000_100_010,
    dir: "mux",
    kind: "turn_started",
    msg: { turnId: "t-20" },
  });
  for (let s = 0; s < 600; s++) {
    allEvents.push({
      sessionId: sid,
      seq: seq++,
      at: 1_700_000_100_100 + s * 1400,
      dir: "in",
      kind: "tool_call",
      msg: {
        method: "session/update",
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: "tool_call",
            toolCallId: `run-${s}`,
            kind: "execute",
            title: `Run step ${s}`,
            status: "completed",
          },
        },
      },
    });
  }
  const lastSeq = seq - 1;
  // First attach page holds only the newest 100 records inside the 600-call running turn.
  const attachPage = allEvents.slice(-100);

  rememberTail(
    sid,
    {
      events: cachedEvents,
      summary: { sessionId: sid, createdAt: 5000, status: "running", cwd: "/tmp", title: "Running Cut Turn" },
      turnOpener: undefined,
      historyExhausted: true,
      queue: [],
      configSeq: 0,
      usageFromSeq: 0,
    },
    true,
    false,
  );

  const emittedRowCounts: number[] = [];
  let finalSnap: any;
  class Host extends MockAcpmuxSocket {
    constructor() {
      super(() => Promise.resolve());
      const hooks = this as any;
      const orig = hooks.answer.bind(this);
      hooks.answer = async (method: string, params: any) => {
        if (method === "_acpmux/sessions") {
          return {
            sessions: [
              { sessionId: sid, createdAt: 5000, status: "running", cwd: "/tmp", title: "Running Cut Turn", lastSeq },
            ],
          };
        }
        if (method === "_acpmux/attach" && params.sessionId === sid) {
          return {
            session: {
              sessionId: sid,
              createdAt: 5000,
              status: "running",
              cwd: "/tmp",
              title: "Running Cut Turn",
              lastSeq,
            },
            events: attachPage,
            hasMore: true,
            lastSeq,
            pageThrough: lastSeq,
            turnOpener: opener,
            settled: null,
          };
        }
        if (
          method === "_acpmux/events" &&
          params.sessionId === sid &&
          params.beforeSeq !== undefined &&
          Number(params.limit) > 1
        ) {
          const before = Number(params.beforeSeq);
          const after = params.afterSeq !== undefined ? Number(params.afterSeq) : 0;
          const limit = Number(params.limit) || 400;
          const slice = allEvents.filter((e) => e.seq < before && e.seq > after);
          const page = slice.slice(-limit);
          return { events: page, hasMore: slice.length > page.length || (after === 0 && (page[0]?.seq ?? 1) > 1) };
        }
        return orig(method, params);
      };
    }
  }

  const client = await AcpmuxDirectClient.connect(
    { ...mockHost, sessionId: sid },
    (s: any) => {
      if (s.sessionId !== sid) return;
      emittedRowCounts.push(s.rows.length);
      finalSnap = s;
    },
    undefined,
    () => new Host() as unknown as WebSocket,
  );
  try {
    // 0 empty or sparse (<= 4 row) torn-down intermediate renders: cached 80 rows stay intact until atomic swap.
    expect(emittedRowCounts.length).toBeGreaterThan(0);
    expect(emittedRowCounts.every((n) => n >= 80)).toBe(true);
    const texts = finalSnap.rows.map((r: any) => r.text ?? "").join("\n");
    expect(texts).toContain("Completed analysis for turn 19.");
    expect(texts).toContain("Long working turn started 14 minutes ago");
  } finally {
    client.close();
  }
});

test("multi-chunk older replay folds incrementally and matches single-shot snapshot oracle", async () => {
  const { AcpmuxDirectClient } = await import("../src/agent-session/acpmux/direct");

  const sid = "multi-chunk-replay";
  const chunks: any[][] = [];
  const allEvents: any[] = [];
  let seq = 1;
  for (let c = 0; c < 24; c++) {
    const chunk: any[] = [];
    for (let t = 0; t < 10; t++) {
      const built = makeTurn(sid, c * 10 + t, seq, 6, 1_700_000_000_000 + (c * 10 + t) * 1000);
      chunk.push(...built.events);
      allEvents.push(...built.events);
      seq = built.nextSeq;
    }
    chunks.push(chunk);
  }

  const chunkCounts: number[] = [];
  let finalSnap: any;
  const client = AcpmuxDirectClient.fed(sid, (s: any) => {
    chunkCounts.push(s.rows.length);
    finalSnap = s;
  });
  client.feed(chunks[chunks.length - 1]!, "snapshot");
  for (let c = chunks.length - 2; c >= 0; c--) {
    client.feed(chunks[c]!, "older");
  }
  client.dispose();

  // Monotonic non-decreasing row count across every chunk.
  for (let i = 1; i < chunkCounts.length; i++) {
    expect(chunkCounts[i]!).toBeGreaterThanOrEqual(chunkCounts[i - 1]!);
  }

  let oracleSnap: any;
  const oracle = AcpmuxDirectClient.fed(sid, (s: any) => {
    oracleSnap = s;
  });
  oracle.feed(allEvents, "snapshot");
  oracle.dispose();

  expect(rowSignature(finalSnap.rows)).toEqual(rowSignature(oracleSnap.rows));
});

test("chatSnapshot recognizes WorkingFor running turn and holds copy while live scroller has open-hold or pending-scroll", async () => {
  const { copyShowsRunningTurn, liveStepsBack } = await import("../src/agent-session/acpmux/chatSnapshot/live");
  const { SNAPSHOT_HOST_TAG, SNAPSHOT_SHOWN_GLOBAL } = await import("../src/agent-session/acpmux/chatSnapshot/shared");

  const localDom = new JSDOM('<!doctype html><body><main id="root"></main></body>', { url: "http://localhost/" });
  const win = localDom.window as unknown as Window & Record<string, unknown>;
  const doc = win.document;

  const rect = (x: number, y: number, w: number, h: number): DOMRect =>
    ({
      x,
      y,
      width: w,
      height: h,
      top: y,
      left: x,
      right: x + w,
      bottom: y + h,
      toJSON: () => ({ x, y, width: w, height: h }),
    }) as DOMRect;

  const host = doc.createElement(SNAPSHOT_HOST_TAG);
  const shadow = host.attachShadow({ mode: "open" });
  shadow.innerHTML = `<div class="acpmux-scroll"><div class="acpmux-row"><div class="cv-worked" data-running-turn="true">Working for 14m 4s</div></div></div>`;
  const copyScroller = shadow.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(copyScroller, "clientHeight", { configurable: true, value: 600 });
  copyScroller.getBoundingClientRect = () => rect(0, 0, 800, 600);
  shadow.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 0, 800, 40);
  doc.body.appendChild(host);

  const root = doc.getElementById("root")!;
  root.innerHTML = `<div class="acpmux-scroll" data-open-hold="true"><div class="acpmux-row">live</div></div>`;
  const liveScroller = root.querySelector<HTMLElement>(".acpmux-scroll")!;
  Object.defineProperty(liveScroller, "clientHeight", { configurable: true, value: 600 });
  liveScroller.getBoundingClientRect = () => rect(0, 0, 800, 600);
  root.querySelector<HTMLElement>(".acpmux-row")!.getBoundingClientRect = () => rect(0, 0, 800, 40);

  const prevWin = scope.window;
  const prevDoc = scope.document;
  scope.window = win;
  scope.document = doc;
  win[SNAPSHOT_SHOWN_GLOBAL] = { at: 0 };

  try {
    // WorkingFor running header is recognized even without LIVE_THINKING in view.
    expect(copyShowsRunningTurn()).toBe(true);
    // Live scroller hidden behind data-open-hold holds the cached snapshot.
    expect(liveStepsBack(doc)).toBe(true);
    // Live scroller hidden behind data-pending-scroll also holds the cached snapshot.
    liveScroller.removeAttribute("data-open-hold");
    liveScroller.setAttribute("data-pending-scroll", "");
    expect(liveStepsBack(doc)).toBe(true);
    // Once both clear and rows fill the view from y=0, snapshot may swap.
    liveScroller.removeAttribute("data-pending-scroll");
    expect(liveStepsBack(doc)).toBe(false);
  } finally {
    scope.window = prevWin;
    scope.document = prevDoc;
  }
});
