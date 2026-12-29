import { describe, expect, it } from "bun:test";
import {
  noteHandedBack,
  onHandedBackRecorded,
  promptRecorded,
  withoutHandedBack,
} from "../src/agent-session/acpmux/handedBack";
import { createComments } from "../src/agent-session/acpmux/queue/comments";
import { setLiveGlyphTrigger } from "../src/agent-session/acpmux/conversation/thinkingGlyphModel";
import {
  attentionTabs,
  parseAttentionTabs,
  setAttentionTabs,
} from "../src/agent-session/acpmux/needsYou/attentionTabs";
import { createLiveLinePulse } from "../src/agent-session/acpmux/conversation/liveLinePulse";
import { LIVE_THINKING } from "../src/agent-session/acpmux/conversation/turns";
import { liveSummary, usageOnly } from "../src/agent-session/acpmux/liveSummary";
import { configureStatusVerbs, DEFAULT_STATUS_VERB_CONFIG } from "../src/agent-session/acpmux/statusVerbs";
import { ReaderScroll } from "../src/agent-session/acpmux/summary/heldWhileScrolling";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

describe("Wave 133 120Hz perf regressions", () => {
  it("handedBack and queue comments use COW notifications with re-entrant unsubscribe safety", () => {
    const calls: string[] = [];
    let unsubB: (() => void) | undefined;
    const unsubA = onHandedBackRecorded(() => {
      calls.push("A");
      unsubB?.();
    });
    unsubB = onHandedBackRecorded(() => {
      calls.push("B");
    });

    noteHandedBack("p-wave133", { text: "hello", attachments: [] });
    promptRecorded("p-wave133");
    expect(calls).toEqual(["A"]);
    expect(withoutHandedBack("top\n\nhello\n\nbottom", "hello")).toBe("top\n\nbottom");
    unsubA();

    const comments = createComments();
    const cHits: string[] = [];
    let unsubC2: (() => void) | undefined;
    const unsubC1 = comments.subscribe(() => {
      cHits.push("c1");
      unsubC2?.();
    });
    unsubC2 = comments.subscribe(() => {
      cHits.push("c2");
    });
    comments.open("row-1");
    expect(cHits).toEqual(["c1"]);
    // Dismissing when already empty should be a no-op.
    comments.dismissUnsent();
    expect(cHits).toEqual(["c1"]);
    unsubC1();
  });

  it("liveLinePulse and liveSummary avoid per-chunk closures and Object.keys allocations", () => {
    const pulse = createLiveLinePulse(() => 5000);
    const hits: string[] = [];
    let unsub2: (() => void) | undefined;
    const unsub1 = pulse.subscribe(() => {
      hits.push("1");
      unsub2?.();
    });
    unsub2 = pulse.subscribe(() => {
      hits.push("2");
    });

    const row1 = {
      id: LIVE_THINKING,
      version: 1,
      quietKey: "a",
      quietAt: 10,
      heardKey: "h1",
      heardAt: 10,
    } as AcpmuxRow;
    const row2 = {
      id: LIVE_THINKING,
      version: 1,
      quietKey: "a",
      quietAt: 10,
      heardKey: "h1",
      heardAt: 10,
    } as AcpmuxRow;
    const row3 = {
      id: LIVE_THINKING,
      version: 2,
      quietKey: "b",
      quietAt: 20,
      heardKey: "h2",
      heardAt: 20,
    } as AcpmuxRow;
    pulse.note([row1]);
    pulse.note([row2]);
    expect(hits).toEqual([]);
    pulse.note([row3]);
    expect(hits).toEqual(["1"]);
    unsub1();

    const rows: AcpmuxRow[] = [];
    const baseSummary = { usage: { inputTokens: 1 }, model: "opus" } as unknown as NonNullable<
      AcpmuxSnapshot["summary"]
    >;
    const nextSummary = { usage: { inputTokens: 2 }, model: "opus" } as unknown as NonNullable<
      AcpmuxSnapshot["summary"]
    >;
    const snapA = { rows, summary: baseSummary, sessionId: "s1" } as unknown as AcpmuxSnapshot;
    const snapB = { rows, summary: nextSummary, sessionId: "s1" } as unknown as AcpmuxSnapshot;
    const snapC = { rows, summary: nextSummary, sessionId: "s2" } as unknown as AcpmuxSnapshot;
    expect(usageOnly(snapA, snapB)).toBe(true);
    expect(usageOnly(snapA, snapC)).toBe(false);

    const lsHits: string[] = [];
    const unsubLs = liveSummary.subscribe(() => lsHits.push("ls"));
    liveSummary.set(baseSummary, nextSummary);
    expect(lsHits).toEqual(["ls"]);
    liveSummary.clear();
    unsubLs();
  });

  it("attentionTabs, statusVerbs, thinkingGlyphModel, and ReaderScroll preserve semantics", () => {
    const rawTabs = [
      { kind: "tab", tabId: "t1", reason: "check", workspaceTitle: "W", tabTitle: "T1", atMs: 200 },
      { kind: "tab", tabId: "t2", reason: "review", workspaceTitle: "W", tabTitle: "T2", atMs: 500 },
    ];
    const parsed = parseAttentionTabs(rawTabs);
    expect(parsed.map((t) => t.tabId)).toEqual(["t2", "t1"]);
    setAttentionTabs(rawTabs);
    expect(attentionTabs().length).toBe(2);
    setAttentionTabs([]);
    expect(attentionTabs().length).toBe(0);

    setLiveGlyphTrigger("execute");
    setLiveGlyphTrigger("thinking");

    configureStatusVerbs({ "agentPane.display.statusVerbs.mode": "rotate" });
    configureStatusVerbs(DEFAULT_STATUS_VERB_CONFIG);

    let pendingCb: (() => void) | undefined;
    const scroll = new ReaderScroll(
      {
        setTimer(cb) {
          pendingCb = cb;
          return 1;
        },
        clearTimer() {
          pendingCb = undefined;
        },
      },
      50,
    );
    const states: boolean[] = [];
    const unsub = scroll.subscribe(() => states.push(scroll.read()));
    scroll.scrolled();
    expect(states).toEqual([true]);
    pendingCb?.();
    expect(states).toEqual([true, false]);
    unsub();
  });
});
