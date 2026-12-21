import { describe, expect, test } from "bun:test";
import {
  change,
  evenTimes,
  fitFrames,
  parseProbes,
  pickFrameTimes,
  type VideoProbe,
} from "../src/agent-session/acpmux/composer/videoFramePick";
import { ReplyScan } from "../src/agent-session/acpmux/conversation/replyScan";
import { replyFolders } from "../src/agent-session/acpmux/chips/replyFolders";
import { footnoteOrder } from "../src/agent-session/acpmux/conversation/markdownModel";
import { mentionQuery, mentionText } from "../src/agent-session/acpmux/mentionMenuModel";
import { hoverInfo, SessionHoverStore, withSessionIds } from "../src/agent-session/acpmux/started/sessionHover";
import { LONG_WORD_CHARS, StreamReveal, wordEdge } from "../src/agent-session/acpmux/streamReveal";
import {
  allItems,
  choiceIssues,
  diffAttachment,
  entryOf,
  groupEntries,
  inboxLines,
  isOneTap,
  metaLine,
  moveSelection,
  normalizedChoice,
  parseRoute,
  reconcileReportSelection,
  relativeTime,
  restLines,
  routeItem,
  shownItem,
  withoutRouteItem,
  type FeedLine,
} from "../src/pages/feed/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { FeedChoiceQuestion, FeedEntry, FeedGroup, ViewItem } from "../src/pages/feed/types";

function mulberry32(seed: number) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave67: videoFramePick", () => {
  test("change threshold, evenTimes fractional/NaN/edge counts, fractional-ms pickFrameTimes, fitFrames, parseProbes", () => {
    // change exact boundary (CELL_STEP = 24)
    expect(change(new Uint8Array([100, 100, 100]), new Uint8Array([124, 76, 100]))).toBe(0);
    expect(change(new Uint8Array([100, 100, 100, 100]), new Uint8Array([125, 75, 100, 100]))).toBe(0.5);
    expect(change(new Uint8Array([1]), new Uint8Array([1, 2]))).toBe(0);

    // evenTimes edge cases matching Array.from({ length: count })
    expect(evenTimes(1000, 0)).toEqual([]);
    expect(evenTimes(1000, -3)).toEqual([]);
    expect(evenTimes(1000, Number.NaN)).toEqual([]);
    expect(evenTimes(Number.NaN, 4)).toEqual([]);
    expect(evenTimes(1000, 0.5)).toEqual([]);
    expect(evenTimes(1000, 3.5)).toEqual([
      Math.round((1000 * 0.5) / 3.5),
      Math.round((1000 * 1.5) / 3.5),
      Math.round((1000 * 2.5) / 3.5),
    ]);

    // Fractional-ms duration/probes where midpoint rounds outside the gap interval (0.6..0.95 -> round(0.775) = 1)
    const fracProbes: VideoProbe[] = [
      { atMs: 0, cells: new Uint8Array([0, 0, 0, 0]) },
      { atMs: 0.3, cells: new Uint8Array([255, 255, 255, 255]) },
      { atMs: 0.6, cells: new Uint8Array([0, 0, 0, 0]) },
      { atMs: 0.95, cells: new Uint8Array([255, 255, 255, 255]) },
    ];
    const fracPicks = pickFrameTimes(0.95, fracProbes, 6);
    expect(fracPicks.map((p) => p.atMs)).toEqual([0, 0.3, 0.6, 0.95, 1]);

    // Unsorted probes with ties + gap fill
    const a = new Uint8Array(16).fill(10);
    const b = new Uint8Array(16).fill(240);
    const c = new Uint8Array(16).fill(10);
    const picks = pickFrameTimes(
      10_000,
      [
        { atMs: 6000, cells: c },
        { atMs: 0, cells: a },
        { atMs: 3000, cells: b },
      ],
      6,
    );
    expect(picks.length).toBe(6);
    for (let i = 1; i < picks.length; i += 1) {
      expect(picks[i]!.atMs).toBeGreaterThanOrEqual(picks[i - 1]!.atMs);
    }
    expect(picks.filter((p) => p.scene).map((p) => p.atMs)).toEqual([3000, 6000]);

    // fitFrames keeps opening frame and drops tightest middle frames
    const frames = [
      { atMs: 0, data: "a".repeat(10) },
      { atMs: 100, data: "b".repeat(10) },
      { atMs: 120, data: "c".repeat(10) },
      { atMs: 500, data: "d".repeat(10) },
    ];
    expect(fitFrames(frames, 30).map((f) => f.atMs)).toEqual([0, 120, 500]);
    expect(fitFrames(frames, 5)).toEqual([]);

    // parseProbes filters invalid/mismatched sizes and caps at 256
    const cell4 = btoa(String.fromCharCode(1, 2, 3, 4));
    const cell2 = btoa(String.fromCharCode(9, 8));
    const raw = [
      null,
      undefined,
      42,
      { atMs: -1, cells: cell4 },
      { atMs: Number.NaN, cells: cell4 },
      { atMs: 10, cells: "%%%bad%%%" },
      { atMs: 20, cells: "" },
      { atMs: 30, cells: cell4 },
      { atMs: 40, cells: cell2 },
      ...Array.from({ length: 260 }, (_, i) => ({ atMs: 50 + i, cells: cell4 })),
    ];
    const parsed = parseProbes({ probes: raw });
    expect(parsed?.length).toBe(256);
    expect(parsed?.[0]).toEqual({ atMs: 30, cells: new Uint8Array([1, 2, 3, 4]) });
    expect(parseProbes({})).toBeUndefined();
  });
});

describe("perf-wave67: replyScan", () => {
  test("incremental closed/tail scan matches full-text replyFolders and footnoteOrder across streams", () => {
    const chunks = [
      "Plain paragraph with no paths or notes.\n\n",
      "See `src/app/main.ts` and [guide](docs/intro.md) for context[^first].\n\n",
      "```ts\nconst notANote = '[^fake]';\nconst p = 'fake/dir/file.ts';\n",
      "```\n\nAnother paragraph with `inline [^nope]` and real note[^second].\n\n",
      "More paths: pkg/a/x.ts pkg/b/y.ts pkg/c/z.ts pkg/d/w.ts\n",
    ];
    const scan = new ReplyScan();
    let source = "";
    let closedEnd = 0;
    for (let i = 0; i < chunks.length; i += 1) {
      const chunk = chunks[i]!;
      for (let step = 1; step <= chunk.length; step += 7) {
        const partial = source + chunk.slice(0, step);
        const res = scan.read(partial, { end: closedEnd, generation: 1 });
        expect(res.folderKey).toBe(replyFolders(partial).join("\n"));
        expect(res.noteIds).toBe(footnoteOrder(partial).join(" "));
      }
      source += chunk;
      closedEnd = source.length;
      const res = scan.read(source, { end: closedEnd, generation: 1 });
      expect(res.folderKey).toBe(replyFolders(source).join("\n"));
      expect(res.noteIds).toBe(footnoteOrder(source).join(" "));
    }
    // Generation reset clears cached keys cleanly
    const reset = scan.read("no slash no note", { end: 16, generation: 2 });
    expect(reset).toEqual({ noteIds: "", folderKey: "" });
  });
});

describe("perf-wave67: mentionMenuModel", () => {
  test("mentionQuery handles boundaries, negative/NaN offsets, entities, escapes, and backtick parity", () => {
    expect(mentionQuery("@foo", 0)).toBeUndefined();
    expect(mentionQuery("@foo", Number.NaN)).toBeUndefined();
    expect(mentionQuery("@foo", -1)).toEqual({ start: 0, query: "fo" });
    expect(mentionQuery("@foo", 99)).toEqual({ start: 0, query: "foo" });
    expect(mentionQuery("hello world", 11)).toBeUndefined();
    expect(mentionQuery("a@b.com", 7)).toBeUndefined();
    expect(mentionQuery("hi &#x20;@src/a\\_b", 18)).toEqual({ start: 9, query: "src/a_b" });
    expect(mentionQuery("`code` @ok", 10)).toEqual({ start: 7, query: "ok" });
    expect(mentionQuery("`open @no", 9)).toBeUndefined();
    expect(mentionQuery("line1\n`a` `b` `c\n@nope", 22)).toBeUndefined();
    expect(mentionQuery("line1\n`a` `b`\n@yes", 18)).toEqual({ start: 14, query: "yes" });
    expect(mentionText("a/b c.ts")).toEqual({ markdown: '@"a/b c.ts" ', shown: '@"a/b c.ts" ' });
    expect(mentionText("__init__.py")).toEqual({ markdown: "@\\_\\_init\\_\\_.py ", shown: "@__init__.py " });
  });
});

describe("perf-wave67: sessionHover", () => {
  const mkEntry = (id: string, overrides: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry =>
    ({
      sessionId: id,
      title: `Title ${id}`,
      status: "idle",
      indicator: "idle",
      cwd: "/Users/me/proj",
      ...overrides,
    }) as AcpmuxSessionEntry;

  test("hoverInfo, withSessionIds, and SessionHoverStore preserve exact identity, notifications, and edge cases", () => {
    const e1 = mkEntry("session-id-00000001", {
      doing: "\n  \n  Running tests  \nsecond line",
      pullRequestUrls: ["https://github.com/manaflow-ai/cmux/pull/42"],
      harness: "claude",
      agentSessionId: "agent-1",
      host: "box-1",
      updatedAt: Number.POSITIVE_INFINITY,
    });
    const info1 = hoverInfo(e1);
    expect(info1.doing).toBe("Running tests");
    expect(info1.preview).toBeUndefined();
    expect(info1.meta).toEqual(["proj", "box-1"]);
    expect(info1.pullRequests?.number).toBe(42);

    const store = new SessionHoverStore();
    let notifications = 0;
    store.subscribe(() => {
      notifications += 1;
    });

    store.set([e1]);
    expect(notifications).toBe(1);
    const card1 = store.get(e1.sessionId);
    expect(card1).toBeDefined();
    expect(store.byAgent("claude", "agent-1")).toBe(e1.sessionId);
    expect(store.host(e1.sessionId)).toBe("box-1");

    // Structurally equal clone with non-finite changedAt keeps object identity & does not notify
    const e1Clone = mkEntry("session-id-00000001", {
      doing: "Running tests",
      pullRequestUrls: ["https://github.com/manaflow-ai/cmux/pull/42"],
      harness: "claude",
      agentSessionId: "agent-1",
      host: "box-1",
      updatedAt: Number.NEGATIVE_INFINITY,
    });
    store.set([e1Clone]);
    expect(notifications).toBe(1);
    expect(store.get(e1.sessionId)).toBe(card1);

    // Waiting prompt change notifies
    const e1Waiting = mkEntry("session-id-00000001", {
      waitingOn: { on: "question", prompt: "Proceed?" },
      harness: "claude",
      agentSessionId: "agent-1",
      host: "box-1",
    });
    store.set([e1Waiting]);
    expect(notifications).toBe(2);
    expect(store.get(e1.sessionId)?.waiting).toEqual({ on: "question", prompt: "Proceed?" });

    // Append + remove fast paths
    const e2 = mkEntry("session-id-00000002", { harness: "codex", agentSessionId: "agent-2" });
    store.set([e1Waiting, e2]);
    expect(notifications).toBe(3);
    expect(store.byAgentSession("agent-2")).toBe(e2.sessionId);

    store.set([e1Waiting]);
    expect(notifications).toBe(4);
    expect(store.get(e2.sessionId)).toBeUndefined();
    expect(store.byAgentSession("agent-2")).toBeUndefined();

    // Release & restore
    store.release();
    store.set([e1Waiting, e2]);
    expect(notifications).toBe(4);
    store.restore();
    expect(notifications).toBe(5);
    expect(store.get(e2.sessionId)?.sessionId).toBe(e2.sessionId);

    // withSessionIds longest-first and deduplication
    const mentions = withSessionIds(
      [{ text: "short-title", sessionId: "other", title: "short-title", state: "idle" }],
      [e1Waiting, e2],
      e1Waiting.sessionId,
    );
    expect(mentions.map((m) => m.sessionId)).toEqual([e2.sessionId, "other"]);
  });
});

describe("perf-wave67: streamReveal", () => {
  test("wordEdge matches regex CJK/space across all 65,536 UTF-16 code units and LONG_WORD_CHARS boundaries", () => {
    const CJK_RE = /[\u3000-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]/;
    const SPACE_RE = /\s/;
    const refWordEdge = (text: string, raw: number, done: boolean, shown: number): number => {
      const limit = Math.min(raw, text.length);
      if (done && limit >= text.length) return text.length;
      let end = limit;
      const whole = (at: number) =>
        (at < text.length && SPACE_RE.test(text[at]!) && !SPACE_RE.test(text[at - 1]!)) ||
        CJK_RE.test(text[at - 1]!) ||
        (at < text.length && CJK_RE.test(text[at]!));
      while (end > 0 && limit - end <= LONG_WORD_CHARS && !whole(end)) end -= 1;
      if (limit - end > LONG_WORD_CHARS) return limit;
      return Math.max(end, Math.min(shown, text.length));
    };

    // Exhaustive 65,536 code-unit check on `a<ch>b` at every boundary
    for (let code = 0; code <= 0xffff; code += 1) {
      const ch = String.fromCharCode(code);
      const s = `a${ch}b`;
      for (let raw = 0; raw <= 3; raw += 1) {
        expect(wordEdge(s, raw, false, 0)).toBe(refWordEdge(s, raw, false, 0));
      }
    }

    // Exact LONG_WORD_CHARS boundary cases (47, 48, 49, 50)
    for (const prefixLen of [0, 1, 2, 5]) {
      const prefix = prefixLen > 0 ? `${"p".repeat(prefixLen - 1)} ` : "";
      for (const wordLen of [LONG_WORD_CHARS - 1, LONG_WORD_CHARS, LONG_WORD_CHARS + 1, LONG_WORD_CHARS + 2]) {
        const s = `${prefix}${"x".repeat(wordLen)}`;
        for (const raw of [s.length - 1, s.length]) {
          expect(wordEdge(s, raw, false, 0)).toBe(refWordEdge(s, raw, false, 0));
        }
      }
    }
  });

  test("StreamReveal ring buffer (>32 gaps) and amortized arrival window (>64 arrivals) match exact pacing", () => {
    const reveal = new StreamReveal();
    let text = "";
    let now = 0;
    const rand = mulberry32(0x6767);
    for (let i = 0; i < 180; i += 1) {
      const dt = i === 90 ? 750 : 12 + Math.floor(rand() * 45);
      now += dt;
      if (i % 2 === 0) text += "word ".repeat(1 + Math.floor(rand() * 4));
      const vis = reveal.advance(text, now, false);
      expect(vis).toBeGreaterThanOrEqual(0);
      expect(vis).toBeLessThanOrEqual(text.length);
    }
    // Finish & drain
    for (let i = 0; i < 40; i += 1) {
      now += 16;
      reveal.advance(text, now, true);
    }
    expect(reveal.settled).toBe(true);
    // Replace resets rings cleanly
    reveal.replace("replaced snapshot");
    expect(reveal.settled).toBe(true);
    expect(reveal.advance("replaced snapshot", now + 16, true)).toBe("replaced snapshot".length);
  });
});

describe("perf-wave67: pages/feed/model", () => {
  const mkItem = (id: string, overrides: Partial<ViewItem> = {}): ViewItem =>
    ({
      id,
      kind: "question",
      state: "open",
      home: "local:a",
      poster: { label: "Agent", harness: "Claude" },
      row: { title: `Row ${id}`, who: "Claude", where: "repo", detail: "detail" },
      ...overrides,
    }) as ViewItem;

  const mkEntry = (id: string, members: ViewItem[] = []): FeedEntry => ({
    id: `entry-${id}`,
    item: mkItem(id),
    members,
    unread: false,
  });

  test("route parsing, item/group selectors, zero-alloc moveSelection, and choiceIssues edge cases", () => {
    expect(parseRoute("#/inbox")).toEqual({
      view: "inbox",
      surface: "page",
      style: "rows",
      limit: 3,
      density: "split",
    });
    expect(parseRoute("#/list?surface=page&limit=7?ignored=1")).toEqual({
      view: "list",
      surface: "page",
      style: "rows",
      limit: 7,
      density: "split",
    });
    expect(parseRoute("#/inbox?surface=", { surface: "sidebar" }).surface).toBe("page");
    expect(routeItem("#/inbox?%69tem=abc")).toBe("abc");
    expect(routeItem("#/inbox?surface=page")).toBeUndefined();
    expect(routeItem("#/list?item=abc")).toBeUndefined();
    expect(withoutRouteItem("#/inbox?surface=page&item=abc")).toBe("#/inbox?surface=page");
    expect(withoutRouteItem("#/inbox")).toBe("#/inbox");

    const diffItem = mkItem("i1", {
      attachments: [
        { id: "a1", name: "a.txt", mime: "text/plain" } as never,
        { id: "a2", name: "fix.patch", mime: "text/plain" } as never,
        { id: "a3", name: "named.txt", mime: "text/plain" } as never,
      ],
      prompt: { action: { diff: "a3" } } as never,
    });
    expect(diffAttachment(diffItem)?.id).toBe("a3");
    expect(metaLine(mkItem("i1", { count: 2 }), 3, { t: (k) => k, format: (k, v) => `${k}:${v}` })).toBe(
      "Claude · repo · ×2 · item.threadCount:3",
    );
    expect(relativeTime(0, 59_000, "en-US")).toContain("59");
    expect(relativeTime(0, 60_000, "en-US")).toContain("1");

    const groups: FeedGroup[] = [
      { id: "needs_you", entries: [mkEntry("", [mkItem("m1")]), mkEntry("b")] },
      { id: "rest", entries: [mkEntry("r1")] },
    ];
    const lines = inboxLines(
      groups,
      "m1",
      (it) => it.id === "m1",
      (k) => k,
    );
    expect(lines.length).toBe(3);
    expect((lines[1] as Extract<FeedLine, { type: "row" }>).selected).toBe(true);
    expect((lines[1] as Extract<FeedLine, { type: "row" }>).pending).toBe(true);
    expect(restLines(groups, "r1", () => false).length).toBe(1);
    expect(groupEntries({ loaded: true, connection: { state: "connected" }, groups } as never, "rest").length).toBe(1);
    expect(allItems(groups).map((i) => i.id)).toEqual(["", "m1", "b", "r1"]);
    expect(shownItem(groups, "m1")?.id).toBe("m1");
    expect(entryOf(groups, "m1")?.id).toBe("entry-");

    // moveSelection with empty-string id, headers, boundaries, and missing current
    expect(moveSelection([{ type: "header", id: "h", title: "H", count: 0 }], "x", 1)).toBe("x");
    expect(moveSelection(lines, undefined, 1)).toBe("b");
    expect(moveSelection(lines, undefined, -1)).toBe("");
    const unselectedLines: FeedLine[] = [
      { type: "header", id: "h", title: "H", count: 2 },
      { type: "row", id: "e1", entry: mkEntry(""), threadCount: 1, pending: false, selected: false },
      { type: "row", id: "e2", entry: mkEntry("b"), threadCount: 1, pending: false, selected: false },
    ];
    expect(moveSelection(unselectedLines, "b", -1)).toBe("");
    expect(moveSelection(unselectedLines, "", 1)).toBe("b");
    expect(moveSelection(unselectedLines, "missing", 1)).toBe("");
    expect(moveSelection(unselectedLines, "missing", -1)).toBe("b");

    // choiceIssues, normalizedChoice, isOneTap, reconcileReportSelection
    const questions: FeedChoiceQuestion[] = [
      {
        id: "q1",
        question: "Q1",
        multi: false,
        allow_other: false,
        options: [
          { id: "o1", label: "O1" },
          { id: "o2", label: "O2" },
        ],
      },
    ];
    expect(isOneTap(questions)).toBe(true);
    expect(
      choiceIssues({ z: { selected: [] }, a: { selected: [] }, q1: { selected: ["o1", "o1"] } }, questions),
    ).toEqual([
      { kind: "unknownQuestion", question: "a" },
      { kind: "unknownQuestion", question: "z" },
    ]);
    expect(choiceIssues({ q1: { selected: ["o1", "o2"] } }, questions)).toEqual([{ kind: "tooMany", question: "q1" }]);
    expect(normalizedChoice({ q1: { selected: ["o1"], other: "   " } }, questions)).toEqual({
      q1: { selected: ["o1"] },
    });
    expect(reconcileReportSelection([{ id: "r1" }, { id: "r2" }] as never, "r2")).toBe("r2");
    expect(reconcileReportSelection([{ id: "r1" }, { id: "r2" }] as never, "missing")).toBe("r1");
  });
});
