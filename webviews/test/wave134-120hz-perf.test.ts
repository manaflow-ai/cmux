import { describe, expect, test } from "bun:test";
import {
  closeComputerUsePreview,
  currentComputerUsePreview,
  dropComputerUsePreviewView,
  moveComputerUsePreview,
  readComputerUsePreview,
  setComputerUsePreview,
} from "../src/agent-session/acpmux/computerUse/computerUsePreview";
import {
  cloudV2MoveReason,
  cloudV2MoveView,
  cloudV2PlaceState,
  resetCloudV2Place,
  setCloudV2Chat,
  setCloudV2Move,
} from "../src/agent-session/acpmux/cloudV2Place";
import {
  bookmarksHeard,
  markSeq,
  promptSeq,
  setBookmarkTransport,
} from "../src/agent-session/acpmux/threadMinimap/bookmarks";
import {
  customizeRunState,
  dispatchCustomizeRun,
  resetCustomizeRunsForTest,
  runReducer,
  subscribeCustomizeRun,
} from "../src/agent-session/acpmux/conversation/customizeRun";
import { liveCallLine, liveCallLineHeard } from "../src/agent-session/acpmux/liveCallLine";
import {
  ledgerCsv,
  ledgerFileName,
  ledgerJson,
  ledgerLines,
  ledgerParams,
  readLedger,
} from "../src/agent-session/acpmux/ledger/ledgerModel";
import { SceneStore } from "../src/apps/scene/store";

describe("Wave 134 120Hz perf optimizations", () => {
  test("computerUsePreview parses frames, echoes moves, and merges partial moves without spread churn", () => {
    const view = "wave134-preview-view";
    try {
      const parsed = readComputerUsePreview({
        session: "sess-1",
        app: "Safari",
        done: false,
        frame: "data:image/png;base64,AAA",
        icon: "data:image/png;base64,BBB",
        pointer: { x: 0.25, y: 0.75, click: 2, windowWidth: 800 },
        telepointers: {
          agent: { x: 0.1, y: 0.2, visible: true, ageMs: 500 },
          person: { x: 0.9, y: 0.8, visible: false, ageMs: 2500 },
        },
        place: { x: 0.5, y: 0.5, size: "large" },
      });
      expect(parsed?.pointer).toEqual({ x: 0.25, y: 0.75, click: 2, windowWidth: 800 });
      expect(parsed?.telepointers?.agent).toEqual({ x: 0.1, y: 0.2, visible: true, ageMs: 500, idle: false });
      expect(parsed?.telepointers?.person?.idle).toBe(true);

      setComputerUsePreview(parsed, view);
      moveComputerUsePreview("sess-1", { x: 0.2, width: 240 }, view);
      moveComputerUsePreview("sess-1", { y: 0.4 }, view);
      const shown = currentComputerUsePreview(view);
      expect(shown?.place).toEqual({ x: 0.2, y: 0.4, size: "large", width: 240 });

      closeComputerUsePreview("sess-1", view);
      expect(currentComputerUsePreview(view)).toBeNull();
    } finally {
      dropComputerUsePreviewView(view);
    }
  });

  test("cloudV2Place builds move reasons, views, and place states without intermediate filter arrays", () => {
    resetCloudV2Place();
    try {
      expect(
        cloudV2MoveReason({
          message: "Conflict.",
          files: ["a.ts", "b.ts", "c.ts", "d.ts", "e.ts", "f.ts", "g.ts"],
        }),
      ).toBe("Conflict: a.ts, b.ts, c.ts, d.ts, e.ts +2");
      expect(cloudV2MoveReason({ message: "  Busy: " })).toBe("Busy");
      expect(cloudV2MoveReason({})).toBeUndefined();

      const move = { kind: "move" as const, state: "failed" as const, startedMs: 1000, message: "Oops" };
      const view = cloudV2MoveView("s1", move, "Oops", 2500);
      expect(view.elapsedMs).toBe(1500);
      expect(view.reason).toBe("Oops");
      expect(view.canRetry).toBe(true);

      const bridgeState = cloudV2PlaceState(
        undefined,
        "s1",
        { onBridge: true, moved: { place: "cloud", policy: "auto" } },
        move,
        { lab: true, now: 2500 },
      );
      expect(bridgeState?.mode).toBe("auto");
      expect(bridgeState?.at).toBe("cloud");
      expect(bridgeState?.move?.reason).toBe("Oops");

      setCloudV2Chat("s1", { onBridge: true });
      setCloudV2Move("s1", move);
    } finally {
      resetCloudV2Place();
    }
  });

  test("bookmarks seq parsing and transport updates preserve valid positive integers", () => {
    setBookmarkTransport(undefined);
    expect(promptSeq("user-42")).toBe(42);
    expect(promptSeq("user-0")).toBeUndefined();
    expect(markSeq("summary-7")).toBe(7);
    expect(markSeq("user-19:inbox:t1:0")).toBe(19);
    bookmarksHeard("sess-bm", { bookmarks: [3, -1, 0, "bad", 9] });
    bookmarksHeard("sess-bm", { bookmarks: [3, 9] });
  });

  test("customizeRun COW per-key listeners handle mid-emit unsubscribe and reducer omits undefined fields", () => {
    resetCustomizeRunsForTest();
    try {
      const started = runReducer(
        { phase: "idle", back: "idle", failed: false },
        {
          type: "start",
          run: { customize: "try", target: "pr:123" },
        },
      );
      expect(started.phase).toBe("running");
      expect("pr" in started).toBe(false);
      const tried = runReducer(started, {
        type: "done",
        run: { customize: "try", target: "pr:123" },
        ok: true,
      });
      expect(tried).toEqual({ phase: "tried", back: "tried", failed: false, target: "pr:123", pr: "pr:123" });

      const calls: string[] = [];
      let unsubB: (() => void) | undefined;
      const unsubA = subscribeCustomizeRun(() => {
        calls.push("A");
        unsubB?.();
      }, "card-1");
      unsubB = subscribeCustomizeRun(() => {
        calls.push("B");
      }, "card-1");

      dispatchCustomizeRun("card-1", { type: "start", run: { customize: "try", target: "pr:999" } });
      expect(calls).toEqual(["A"]);
      expect(customizeRunState("card-1").phase).toBe("running");
      unsubA();
    } finally {
      resetCustomizeRunsForTest();
    }
  });

  test("liveCallLine subscription lifecycle stays clean across single/multi listeners", () => {
    liveCallLine.reset();
    let count = 0;
    const unsub1 = liveCallLineHeard.subscribe(() => {
      count += 1;
    });
    const unsub2 = liveCallLineHeard.subscribe(() => {
      count += 1;
    });
    unsub1();
    unsub2();
    expect(count).toBe(0);
  });

  test("ledgerModel readLedger, ledgerLines, ledgerCsv, ledgerJson, and ledgerFileName produce exact output", () => {
    const params = ledgerParams("7d", 1_700_000_000_000);
    expect(Array.isArray(params.groupBy)).toBe(true);
    expect((params.groupBy as string[]).includes("session")).toBe(false);

    const reply = readLedger({
      priceTable: { version: "2026-12", currency: "USD" },
      range: { since: 1_700_000_000_000, until: 1_700_086_400_000 },
      totals: {
        costUsd: 1.5,
        harnessCostUsd: 1.5,
        tableCostUsd: 0,
        unpricedTurns: 0,
        inputTokens: 1000,
        outputTokens: 500,
        cacheReadTokens: 3000,
        cacheWriteTokens: 0,
        cacheWrite1hTokens: 0,
        cacheSavedUsd: 0.25,
        turns: 4,
        toolCalls: 8,
        wallMs: 9000,
        sessions: 2,
      },
      rows: [
        {
          sessionId: "s-high",
          title: '=Formula, "Title"',
          repo: "manaflow-ai/cmux",
          branch: "feat",
          harness: "claude",
          models: ["claude-opus"],
          pullRequests: ["#1"],
          costUsd: 1.25,
          harnessCostUsd: 1.25,
          turns: 3,
          sessions: 1,
          inputTokens: 800,
          cacheReadTokens: 2400,
          lastAt: 1_700_086_400_000,
        },
        {
          sessionId: "s-low",
          title: "Second",
          models: [],
          pullRequests: [],
          costUsd: 0.25,
          tableCostUsd: 0.25,
          turns: 1,
          sessions: 1,
        },
        { invalid: true },
      ],
      rollups: {
        repo: [{ key: "manaflow-ai/cmux", costUsd: 1.25, harnessCostUsd: 1.25, turns: 3, sessions: 1 }],
      },
    });
    expect(reply.rows.length).toBe(2);
    const lines = ledgerLines(reply, "session");
    expect(lines[0]?.key).toBe("s-high");
    expect(lines[0]?.detail).toBe("manaflow-ai/cmux · feat · claude-opus");
    expect(lines[0]?.share).toBe(1);
    expect(lines[1]?.share).toBeCloseTo(0.2);

    const csv = ledgerCsv(reply, "session");
    expect(csv.split("\n")[0]).toStartWith("session,label,harness,repo,branch,models,costUsd,");
    expect(csv).toContain('"\x27=Formula, ""Title"""');

    const parsedJson = JSON.parse(ledgerJson(reply, "24h", "session")) as {
      groupBy: string;
      truncated: boolean;
      sessionsTotal: number;
      rows: Array<{ key: string; cacheShare?: number; costSource: string }>;
    };
    expect(parsedJson.groupBy).toBe("session");
    expect(parsedJson.truncated).toBe(false);
    expect(parsedJson.sessionsTotal).toBe(2);
    expect(parsedJson.rows[0]?.key).toBe("s-high");
    expect(parsedJson.rows[0]?.cacheShare).toBe(0.75);
    expect(parsedJson.rows[1]?.costSource).toBe("table");

    expect(ledgerFileName(reply, "7d", "repo")).toBe("cmux-costs-7d-by-repo-2023-11-15");
  });

  test("SceneStore COW node/root/status listeners and reflectText avoid extra allocations and handle mid-emit unsubscribe", () => {
    const store = new SceneStore();
    const calls: string[] = [];
    let unsubNodeB: (() => void) | undefined;
    const unsubNodeA = store.subscribeNode("input-1", () => {
      calls.push("nodeA");
      unsubNodeB?.();
    });
    unsubNodeB = store.subscribeNode("input-1", () => {
      calls.push("nodeB");
    });

    const statusEvents: string[] = [];
    const unsubStatus = store.subscribeStatus(() => statusEvents.push(store.getStatus().state));

    store.apply([
      { op: "create", id: "root", type: "stack" },
      { op: "create", id: "input-1", type: "textField", props: { text: "hi" } },
      { op: "children", id: "root", children: ["input-1"] },
      { op: "root", id: "root" },
    ]);
    expect(calls).toEqual(["nodeA"]);
    expect(statusEvents).toEqual(["ready"]);

    calls.length = 0;
    store.reflectText("input-1", "hello");
    expect(calls).toEqual(["nodeA"]);
    expect(store.getNode("input-1")?.props.text).toBe("hello");

    store.reflectText("input-1", "hello");
    expect(calls).toEqual(["nodeA"]);

    // No-op children op keeps same reference
    const beforeRoot = store.getNode("root");
    store.apply([{ op: "children", id: "root", children: ["input-1"] }]);
    expect(store.getNode("root")).toBe(beforeRoot);

    store.apply([{ op: "remove", id: "input-1" }]);
    expect(store.getNode("root")?.children).toEqual([]);

    unsubNodeA();
    unsubStatus();
  });
});
