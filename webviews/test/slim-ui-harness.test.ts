// Unit & loopback-daemon tests for the slim transcript/GUI fast-check & visual-iteration CLI
// (`webviews/scripts/agent-pane/slim-ui.ts` and `slim-ui/{ndjson,scenarios,probes,daemon,bundle}.ts`).
import { afterAll, describe, expect, test } from "bun:test";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { parseSlimUiArgs, WEBVIEWS_ROOT } from "../scripts/agent-pane/slim-ui";
import { ensureSlimPreviewBundle, serveSlimPreviewBundle } from "../scripts/agent-pane/slim-ui/bundle";
import { startSlimReplayDaemon } from "../scripts/agent-pane/slim-ui/daemon";
import {
  loadNdjsonFile,
  parseNdjsonEvents,
  parseSliceSpec,
  sliceEvents,
  summarizeEvents,
} from "../scripts/agent-pane/slim-ui/ndjson";
import { evaluateSlimUiMetrics, type SlimUiMetrics } from "../scripts/agent-pane/slim-ui/probes";
import {
  buildEventsReplayScenario,
  buildSlimScenario,
  listSlimScenarios,
  SLIM_SCENARIO_IDS,
} from "../scripts/agent-pane/slim-ui/scenarios";

const tempDirs: string[] = [];
afterAll(() => {
  for (const dir of tempDirs) {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("slim-ui ndjson loader and slicer", () => {
  test("parses raw SessionEvent, _acpmux/event envelopes, and session/update notifications", () => {
    const raw = [
      JSON.stringify({
        seq: 10,
        at: 1789644301100,
        dir: "mux",
        kind: "user_message",
        sessionId: "sess-abc",
        msg: { text: "Fix markdown emphasis" },
      }),
      "",
      "{not valid json",
      JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/event",
        params: {
          seq: 11,
          at: 1789644301200,
          dir: "mux",
          kind: "turn_started",
          sessionId: "sess-abc",
          msg: { prompt: "Fix markdown emphasis" },
        },
      }),
      JSON.stringify({
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          _meta: { acpmux: { seq: 12, at: 1789644301300 } },
          sessionId: "sess-abc",
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Hello **world**" } },
        },
      }),
    ].join("\n");

    const { events, skippedLines } = parseNdjsonEvents(raw);
    expect(skippedLines).toBe(1);
    expect(events).toHaveLength(3);
    expect(events.map((e) => [e.seq, e.dir, e.kind, e.sessionId])).toEqual([
      [10, "mux", "user_message", "sess-abc"],
      [11, "mux", "turn_started", "sess-abc"],
      [12, "in", "agent_message_chunk", "sess-abc"],
    ]);

    const summary = summarizeEvents(events);
    expect(summary.sessionId).toBe("sess-abc");
    expect(summary.title).toBe("Fix markdown emphasis");
    expect(summary.status).toBe("running");
    expect(summary.turnCount).toBe(1);
  });

  test("parses slice specs and slices by seq or 1-based record index cleanly", () => {
    expect(parseSliceSpec("5..20")).toEqual({ mode: "auto", start: 5, end: 20 });
    expect(parseSliceSpec("10..")).toEqual({ mode: "auto", start: 10, end: undefined });
    expect(parseSliceSpec("..15")).toEqual({ mode: "auto", start: undefined, end: 15 });
    expect(parseSliceSpec("7")).toEqual({ mode: "auto", start: 7, end: 7 });
    expect(parseSliceSpec("seq:100..120")).toEqual({ mode: "seq", start: 100, end: 120 });
    expect(parseSliceSpec("idx:2..4")).toEqual({ mode: "index", start: 2, end: 4 });
    expect(() => parseSliceSpec("20..5")).toThrow();
    expect(() => parseSliceSpec("..")).toThrow();
    expect(() => parseSliceSpec("0..5")).toThrow();

    const synthetic = [100, 101, 102, 103, 104].map((seq) => ({
      sessionId: "s1",
      seq,
      at: 1000 + seq,
      dir: "mux",
      kind: "user_message",
      msg: { text: `msg-${seq}` },
    }));

    // Auto-mode matches seq when bounds lie inside the file's seq range.
    const bySeq = sliceEvents(synthetic, parseSliceSpec("101..103"));
    expect(bySeq.map((e) => e.msg.text)).toEqual(["msg-101", "msg-102", "msg-103"]);
    expect(bySeq.map((e) => e.seq)).toEqual([1, 2, 3]);

    // Auto-mode falls back to 1-based record index when bounds are 1..2 below minSeq (100).
    const byAutoIndex = sliceEvents(synthetic, parseSliceSpec("1..2"));
    expect(byAutoIndex.map((e) => e.msg.text)).toEqual(["msg-100", "msg-101"]);

    // Explicit idx: mode always uses 1-based record index.
    const byExplicitIndex = sliceEvents(synthetic, parseSliceSpec("idx:4..5"));
    expect(byExplicitIndex.map((e) => e.msg.text)).toEqual(["msg-103", "msg-104"]);
  });

  test("loads and slices real acpmux-preview fixture ndjson files", () => {
    const codexFile = path.join(WEBVIEWS_ROOT, "src/agent-session/acpmux-preview/fixtures/agent-session-events.ndjson");
    const loaded = loadNdjsonFile(codexFile, "1..20");
    expect(loaded.totalParsed).toBeGreaterThan(20);
    expect(loaded.events).toHaveLength(20);
    expect(loaded.events[0]?.seq).toBe(1);
    expect(loaded.events[19]?.seq).toBe(20);

    const scenario = buildEventsReplayScenario(loaded);
    expect(scenario.initialEvents.length).toBeGreaterThan(0);
    expect(scenario.duringEvents.length + scenario.afterEvents.length).toBeGreaterThan(0);
    expect(scenario.initialEvents.length + scenario.duringEvents.length + scenario.afterEvents.length).toBe(20);

    const claudeFile = path.join(
      WEBVIEWS_ROOT,
      "src/agent-session/acpmux-preview/fixtures/claude-live-notifications.ndjson",
    );
    const claudeLoaded = loadNdjsonFile(claudeFile, "idx:1..10");
    expect(claudeLoaded.events).toHaveLength(10);
  });
});

describe("slim-ui CLI args, built-in scenarios, and metric evaluator", () => {
  test("parses valid CLI flags and rejects conflicting or invalid flags", () => {
    expect(parseSlimUiArgs(["--dev", "--fixture", "narrow-hat", "--width", "390", "--theme", "light"])).toMatchObject({
      dev: true,
      fixture: "narrow-hat",
      width: 390,
      theme: "light",
    });
    expect(
      parseSlimUiArgs(["--events=events/000001.ndjson", "--slice=10..40", "--browser=webkit", "--json"]),
    ).toMatchObject({
      dev: false,
      events: "events/000001.ndjson",
      slice: "10..40",
      browser: "webkit",
      json: true,
    });
    expect(() => parseSlimUiArgs(["--fixture", "steer-send", "--events", "a.ndjson"])).toThrow(/not both/);
    expect(() => parseSlimUiArgs(["--slice", "1..5"])).toThrow(/requires --events/);
    expect(() => parseSlimUiArgs(["--browser", "firefox"])).toThrow(/chromium.*webkit/);
    expect(() => parseSlimUiArgs(["--bogus"])).toThrow(/unknown option/);
  });

  test("all 5 built-in scenarios produce valid monotonic EventRecords", () => {
    expect(SLIM_SCENARIO_IDS).toEqual([
      "steer-send",
      "markdown-emphasis",
      "annotation-newlines",
      "narrow-hat",
      "subagent-stream",
    ]);
    expect(listSlimScenarios()).toHaveLength(5);
    for (const id of SLIM_SCENARIO_IDS) {
      const scenario = buildSlimScenario(id);
      expect(scenario.id).toBe(id);
      expect(scenario.initialEvents.length).toBeGreaterThan(0);
      expect(scenario.viewport.width).toBeGreaterThanOrEqual(320);
      expect(scenario.initialEvents.map((e) => e.seq)).toEqual(scenario.initialEvents.map((_, i) => i + 1));
    }
    expect(buildSlimScenario("narrow-hat").viewport.width).toBeLessThanOrEqual(420);
  });

  test("evaluateSlimUiMetrics passes clean runs and flags remounts, blank frames, jolts, and overflow", () => {
    const clean: SlimUiMetrics = {
      framesObserved: 42,
      trackedRows: 6,
      rowRemounts: [],
      blankFrames: [],
      layoutJolts: [],
      horizontalOverflowPx: 0,
    };
    expect(evaluateSlimUiMetrics(clean).passed).toBe(true);

    const remount = evaluateSlimUiMetrics({
      ...clean,
      rowRemounts: [{ rowId: "row-1", phase: "during", reason: "node-replaced", atMs: 120 }],
    });
    expect(remount.passed).toBe(false);
    expect(remount.failures[0]).toContain("row remounts");

    const blank = evaluateSlimUiMetrics({
      ...clean,
      blankFrames: [
        { frameIndex: 14, phase: "during", reason: "empty-transcript", rowCount: 0, shellOpacity: 1, textLength: 0 },
      ],
    });
    expect(blank.passed).toBe(false);
    expect(blank.failures[0]).toContain("blank/flash frames");

    const jolt = evaluateSlimUiMetrics({
      ...clean,
      layoutJolts: [{ target: "row:row-1", phase: "during", frameIndex: 18, deltaPx: 24, prevTop: 100, nextTop: 124 }],
    });
    expect(jolt.passed).toBe(false);
    expect(jolt.failures[0]).toContain("layout jolts");

    const overflow = evaluateSlimUiMetrics({ ...clean, horizontalOverflowPx: 18 });
    expect(overflow.passed).toBe(false);
    expect(overflow.failures[0]).toContain("horizontal overflow");
  });
});

describe("slim-ui stand-in daemon and cached esbuild bundle", () => {
  test("daemon speaks initialize, _acpmux/watch, _acpmux/attach, live pushEvent, and session/prompt steer", async () => {
    const scenario = buildSlimScenario("steer-send");
    const daemon = startSlimReplayDaemon({
      events: scenario.initialEvents,
      session: scenario.session,
    });
    const received: Record<string, unknown>[] = [];
    const waiters: Array<() => void> = [];
    const notify = () => {
      for (const wake of waiters.splice(0)) wake();
    };
    const waitFor = (pred: () => boolean) =>
      pred()
        ? Promise.resolve()
        : new Promise<void>((resolve) => {
            const check = () => {
              if (pred()) resolve();
              else waiters.push(check);
            };
            waiters.push(check);
          });

    const ws = new WebSocket(daemon.endpoint);
    try {
      await new Promise<void>((resolve, reject) => {
        ws.addEventListener("open", () => resolve(), { once: true });
        ws.addEventListener("error", (err) => reject(err), { once: true });
      });
      ws.addEventListener("message", (event) => {
        received.push(JSON.parse(String(event.data)) as Record<string, unknown>);
        notify();
      });

      ws.send(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} }));
      ws.send(
        JSON.stringify({ jsonrpc: "2.0", id: 2, method: "_acpmux/attach", params: { sessionId: daemon.sessionId } }),
      );
      await daemon.waitForAttach(5_000);
      await waitFor(() => received.some((m) => m.id === 2));

      const attachReply = received.find((m) => m.id === 2) as { result: { events: unknown[]; lastSeq: number } };
      expect(attachReply.result.events).toHaveLength(scenario.initialEvents.length);

      ws.send(
        JSON.stringify({
          jsonrpc: "2.0",
          id: 3,
          method: "session/prompt",
          params: {
            sessionId: daemon.sessionId,
            prompt: [{ type: "text", text: "steer test" }],
            _meta: { acpmux: { promptId: "p-steer-1", steer: true } },
          },
        }),
      );
      await waitFor(() =>
        received.some(
          (m) =>
            m.method === "_acpmux/event" &&
            (m.params as { kind?: string; msg?: { steer?: boolean } })?.kind === "user_message" &&
            (m.params as { msg?: { steer?: boolean } })?.msg?.steer === true,
        ),
      );
      expect(daemon.getPrompts()).toHaveLength(1);
    } finally {
      ws.close();
      daemon.stop();
    }
  });

  test("ensureSlimPreviewBundle builds cleanly and hits warm cache on repeat call", async () => {
    const cacheDir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-slim-bundle-test-"));
    tempDirs.push(cacheDir);

    const cold = await ensureSlimPreviewBundle({ webviewsRoot: WEBVIEWS_ROOT, cacheDir });
    expect(cold.cacheHit).toBe(false);
    expect(fs.existsSync(path.join(cold.outDir, "index.html"))).toBe(true);
    expect(fs.existsSync(path.join(cold.outDir, "main.js"))).toBe(true);

    const warm = await ensureSlimPreviewBundle({ webviewsRoot: WEBVIEWS_ROOT, cacheDir });
    expect(warm.cacheHit).toBe(true);
    expect(warm.buildMs).toBeLessThan(2_000);

    const srv = serveSlimPreviewBundle(warm.outDir);
    try {
      const res = await fetch(srv.url);
      expect(res.status).toBe(200);
      const html = await res.text();
      expect(html).toContain("./main.js");
    } finally {
      srv.stop();
    }
  });
});
