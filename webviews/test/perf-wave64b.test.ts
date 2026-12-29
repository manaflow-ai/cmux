import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import {
  stackBlankGiven,
  stackRoomFor,
  stackTaken,
  stackToggled,
  stackTrayGiven,
  type StackPass,
  type StackParts,
} from "../src/agent-session/acpmux/list/listStackRoom";
import { isBox, tailRoomFor } from "../src/agent-session/acpmux/list/listTailRoom";
import { RenderTally, ShiftSampler, TOP_COMPONENTS, type ShiftEnv } from "../src/agent-session/acpmux/renderCounts";
import {
  MAX_ARTIFACT_READ_AGE_MS,
  returnBrief,
  type ReturnBriefInput,
} from "../src/agent-session/acpmux/session-info/returnBriefModel";
import {
  clearScrollOrigin,
  layoutScrollTop,
  physicalScrollTop,
  retainScrollOrigin,
  SCROLL_ORIGIN_PROPERTY,
  scrollOrigin,
  type ScrollCoordinateNode,
} from "../src/agent-session/acpmux/conversation/scrollCoordinates";
import {
  ChatDrawn,
  ChatRows,
  drawnKey,
  happenedAfterOpen,
} from "../src/agent-session/acpmux/conversation/openBreakpoint";
import {
  firstReplyCompleted,
  ownChats,
  shareNudgeBlocked,
  type ShareNudgeChat,
  type ShareNudgeContext,
} from "../src/agent-session/acpmux/share/shareNudgeModel";
import {
  directoryReason,
  readNavigator,
  readPicked,
  readSessionInfo,
} from "../src/agent-session/acpmux/teamDirectory/teamDirectoryModel";
import { PENDING_MESSAGES, SINCE_DIVIDER, type AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";

describe("wave64b: listStackRoom", () => {
  test("steady frame preserves object identity and queued array identity", () => {
    const parts: StackParts = { space: 180, tray: 40, notice: 24, copy: 0, card: 96, queued: ["q1", "q2"] };
    const pass: StackPass = {
      follows: true,
      running: true,
      lineLast: true,
      rowsGrew: 0,
      restExtra: 16,
      now: 1000,
      sends: 1,
    };
    const first = stackRoomFor(undefined, parts, pass);
    const second = stackRoomFor(first, { ...parts, queued: ["q1", "q2"] }, pass);
    expect(second).toBe(first);
    expect(second.queued).toBe(first.queued);
  });

  test("handles flow mode, scrolled-up mode, queued prompt merges, and base helpers", () => {
    const flowZero = stackRoomFor(
      undefined,
      { space: 0, tray: 0, notice: 0, copy: 0 },
      {
        follows: true,
        running: false,
        lineLast: false,
        rowsGrew: 0,
        restExtra: 0,
      },
    );
    expect(flowZero.space).toBe(0);
    expect(flowZero.over).toBe(0);

    const flowWithSends = stackRoomFor(
      undefined,
      { space: 0, tray: 0, notice: 0, copy: 0, queued: ["q1"] },
      { follows: true, running: false, lineLast: false, rowsGrew: 0, restExtra: 0, sends: 2 },
    );
    expect(flowWithSends.sends).toBe(2);
    expect(flowWithSends.queued).toEqual(["q1"]);
    expect(
      stackRoomFor(
        flowWithSends,
        { space: 0, tray: 0, notice: 0, copy: 0, queued: ["q1"] },
        { follows: true, running: false, lineLast: false, rowsGrew: 0, restExtra: 0, sends: 2 },
      ),
    ).toBe(flowWithSends);

    const initial = stackRoomFor(
      undefined,
      { space: 220, tray: 40, notice: 10, copy: 0, card: 100, queued: ["a", "b", "c"] },
      { follows: true, running: true, lineLast: false, rowsGrew: 0, restExtra: 16, now: 1000, sends: 1 },
    );
    // Drop "a" and "b" from queue while running -> kept as sent room
    const afterDrop1 = stackRoomFor(
      initial,
      { space: 170, tray: 40, notice: 10, copy: 0, card: 100, queued: ["c"] },
      { follows: true, running: true, lineLast: false, rowsGrew: 0, restExtra: 16, now: 1100, sends: 1 },
    );
    expect(afterDrop1.sent).toBe(50);
    expect(afterDrop1.sentIds).toEqual(["a", "b"]);

    // Drop "c" as well -> merges unique sentIds
    const afterDrop2 = stackRoomFor(
      afterDrop1,
      { space: 130, tray: 40, notice: 10, copy: 0, card: 100, queued: [] },
      { follows: true, running: true, lineLast: false, rowsGrew: 0, restExtra: 16, now: 1200, sends: 1 },
    );
    expect(afterDrop2.sent).toBe(90);
    expect(afterDrop2.sentIds).toEqual(["a", "b", "c"]);

    // Scrolled up keeps reach and returns identical object on unchanged frame
    const up1 = stackRoomFor(
      afterDrop2,
      { space: 140, tray: 40, notice: 20, copy: 0, card: 100, queued: [] },
      { follows: false, running: true, lineLast: false, rowsGrew: 0, restExtra: 16, now: 1250, sends: 1 },
    );
    expect(up1.left).toBe(true);
    const up2 = stackRoomFor(
      up1,
      { space: 140, tray: 40, notice: 20, copy: 0, card: 100, queued: [] },
      { follows: false, running: true, lineLast: false, rowsGrew: 0, restExtra: 16, now: 1250, sends: 1 },
    );
    expect(up2).toBe(up1);

    // Base helpers return exact 16-key StackBase objects without extra frame keys
    const toggled = stackToggled(afterDrop2, true);
    expect(toggled.toggled).toBe(true);
    expect("over" in toggled).toBe(false);
    expect(stackToggled(toggled, true)).toBe(toggled);

    const withNotice = stackTaken(toggled, { space: 130, tray: 40, notice: 10, copy: 0 });
    const blankGiven = stackBlankGiven(withNotice, { space: 130, tray: 20, notice: 5, copy: 0 });
    expect(blankGiven.tray).toBe(20);
    expect(blankGiven.notice).toBe(5);
    expect("over" in blankGiven).toBe(false);

    const trayGiven = stackTrayGiven(toggled, { space: 130, tray: 30, notice: 10, copy: 0 });
    expect(trayGiven.tray).toBe(30);
    expect(trayGiven.toggled).toBe(false);
    expect(trayGiven.reach).toBeUndefined();

    const taken = stackTaken(afterDrop2, { space: 130, tray: 40, notice: 10, copy: 0 });
    expect(taken.sent).toBe(0);
    expect(taken.left).toBe(false);
    expect(stackTaken(taken, { space: 130, tray: 40, notice: 10, copy: 0 })).toBe(taken);
  });
});

describe("wave64b: listTailRoom", () => {
  const makeGeom = (heights: number[]) => {
    const tops: number[] = [];
    let y = 0;
    for (const h of heights) {
      tops.push(y);
      y += h;
    }
    return {
      count: heights.length,
      topAt: (i: number) => tops[i]!,
      heightAt: (i: number) => heights[i]!,
      upperBoundTop: (top: number) => {
        let idx = 0;
        while (idx < tops.length && tops[idx]! <= top) idx += 1;
        return idx;
      },
      end: y,
    };
  };

  test("single-box fast path and multi-box path match exact box give-back semantics", () => {
    const row = (id: string, kind: AcpmuxRow["kind"], status?: string): AcpmuxRow =>
      ({ id, version: 1, at: 1, kind, status }) as AcpmuxRow;

    // Single box removed
    const beforeRows1 = [row("p1", "user"), row("a1", "assistant"), row("qbox", "queuedPrompts")];
    const nowRows1 = [row("p1", "user"), row("a1", "assistant")];
    const gBefore1 = makeGeom([40, 60, 100]);
    const gNow1 = makeGeom([40, 60]);
    const r1 = tailRoomFor(
      { prompt: "p1", hold: 0 },
      { rows: beforeRows1, geometry: gBefore1 as never, end: gBefore1.end, viewTop: 0 },
      { rows: nowRows1, geometry: gNow1 as never, end: gNow1.end, follows: true, running: true },
    );
    // Box gave all 100px -> net change is 0 -> no tail hold accumulated
    expect(r1?.hold).toBe(0);

    // Multiple boxes: one shrinks by 40px, one disappears (80px), plus non-box shrinks by 20px
    const beforeRows2 = [
      row("p1", "user"),
      row("a1", "assistant"),
      row("recap1", "recap"),
      row(SINCE_DIVIDER, "notice"),
      row("fail1", "turnSummary", "failed"),
    ];
    expect(isBox(beforeRows2[2]!)).toBe(true);
    expect(isBox(beforeRows2[3]!)).toBe(true);
    expect(isBox(beforeRows2[4]!)).toBe(true);

    const nowRows2 = [row("p1", "user"), row("a1", "assistant"), row("recap1", "recap"), row(SINCE_DIVIDER, "notice")];
    const gBefore2 = makeGeom([40, 80, 100, 30, 80]);
    const gNow2 = makeGeom([40, 60, 60, 30]);
    const baseRoom = { prompt: "p1", hold: 0 };
    const r2 = tailRoomFor(
      baseRoom,
      { rows: beforeRows2, geometry: gBefore2 as never, end: gBefore2.end, viewTop: 0 },
      { rows: nowRows2, geometry: gNow2 as never, end: gNow2.end, follows: true, running: true },
    );
    // Total shrink = 140px; boxes gave 40 (recap1) + 80 (fail1) = 120px; non-box gave 20px
    expect(r2?.hold).toBe(20);

    // Unchanged hold preserves base object reference
    const same = tailRoomFor(
      r2,
      { rows: nowRows2, geometry: gNow2 as never, end: gNow2.end, viewTop: 0 },
      { rows: nowRows2, geometry: gNow2 as never, end: gNow2.end, follows: true, running: true },
    );
    expect(same).toBe(r2);
  });
});

describe("wave64b: renderCounts", () => {
  test("RenderTally counts minified names, handles whitespace classes, and trims to TOP_COMPONENTS", () => {
    const tally = new RenderTally();
    const makeRoot = (count: number) => {
      const root: Record<string, unknown> = {
        tag: 3,
        type: null,
        elementType: null,
        flags: 0,
        child: null,
        sibling: null,
        alternate: null,
      };
      let prev: Record<string, unknown> | null = null;
      for (let i = 0; i < count; i++) {
        const fn = Object.assign(() => {}, { displayName: i < 5 ? `f${i}` : `Comp${i}` });
        const cls = i === 0 ? "  \t\n first-cls  second-cls " : i === 1 ? "\u00a0unicode-cls other" : `c-${i}`;
        const host = {
          tag: 5,
          type: "div",
          elementType: "div",
          flags: 0,
          child: null,
          sibling: null,
          alternate: null,
          stateNode: { tagName: "DIV", getAttribute: () => cls },
        };
        const node: Record<string, unknown> = {
          tag: 0,
          type: fn,
          elementType: fn,
          flags: 1,
          child: host,
          sibling: null,
          alternate: null,
        };
        if (!prev) root.child = node;
        else prev.sibling = node;
        prev = node;
      }
      return root;
    };

    const tree = makeRoot(TOP_COMPONENTS + 5);
    tally.commit(tree as never);
    const report = tally.report();
    expect(report.commits).toBe(1);
    expect(report.renders).toBe(TOP_COMPONENTS + 5);
    expect(report.mounts).toBe(TOP_COMPONENTS + 5);
    expect(report.top.length).toBe(TOP_COMPONENTS);
    expect(report.other).toBe(5);
    expect(report.top.some((r) => r.component.includes("<div.first-cls>"))).toBe(true);
    expect(report.top.some((r) => r.component.includes("<div.unicode-cls>"))).toBe(true);
  });

  test("ShiftSampler handles steady-order fast path, reordered keys, and input grace window", () => {
    let now = 1000;
    let onInputCb: (() => void) | undefined;
    let frameIndex = 0;
    const frames = [
      [
        { key: "r1", what: "msg", top: 10 },
        { key: "r2", what: "tool", top: 60 },
      ],
      // Steady order, r2 shifts by 12px -> counts
      [
        { key: "r1", what: "msg", top: 10 },
        { key: "r2", what: "tool", top: 72 },
      ],
      // Reordered + new key r3, r1 shifts by 20px -> fallback map counts r1
      [
        { key: "r3", what: "new", top: 0 },
        { key: "r1", what: "msg", top: 30 },
        { key: "r2", what: "tool", top: 72 },
      ],
      // Right after input -> suppressed
      [
        { key: "r3", what: "new", top: 50 },
        { key: "r1", what: "msg", top: 80 },
      ],
    ];
    const env: ShiftEnv = {
      now: () => now,
      positions: () => frames[frameIndex]!,
      onInput: (cb) => {
        onInputCb = cb;
        return () => {
          onInputCb = undefined;
        };
      },
    };
    const sampler = new ShiftSampler(env);
    sampler.frame();
    frameIndex = 1;
    now += 16;
    sampler.frame();
    frameIndex = 2;
    now += 16;
    sampler.frame();
    onInputCb?.();
    frameIndex = 3;
    now += 16;
    sampler.frame();

    const report = sampler.stop();
    expect(report.count).toBe(2);
    expect(report.frames).toBe(2);
    expect(report.max_px).toBe(20);
    expect(onInputCb).toBeUndefined();
  });
});

describe("wave64b: returnBriefModel", () => {
  const validSha = "0123456789abcdef0123456789abcdef01234567";
  const validDigest = "sha256:" + "a1b2c3d4".repeat(8);

  const baseInput = (): ReturnBriefInput => ({
    sessionId: "s1",
    turnId: "t1",
    repository: "manaflow-ai/cmux",
    commit: validSha,
    now: 200_000,
    viewerScope: "org:1",
    observed: { changedPaths: ["a.ts", "b.ts", "a.ts"], previews: 2 },
    run: {
      ownerRead: true,
      sessionId: "s1",
      turnId: "t1",
      commit: validSha,
      kind: "tests",
      state: "succeeded",
      tests: { passed: 10, failed: 0, skipped: 2 },
      repository: "manaflow-ai/cmux",
      githubRunId: 55,
    },
    artifact: {
      ownerRead: true,
      checkedAt: 200_000 - MAX_ARTIFACT_READ_AGE_MS,
      sessionId: "s1",
      turnId: "t1",
      id: "a1",
      path: "out/report.txt",
      revision: validSha,
      digest: validDigest,
      readbackDigest: validDigest,
      scope: "org:1",
      accessible: true,
      expiresAt: 250_000,
    },
    approval: {
      ownerRead: true,
      sessionId: "s1",
      turnId: "t1",
      authority: "reviewer",
      state: "approved",
    },
    pullRequest: {
      ownerRead: true,
      repository: "manaflow-ai/cmux",
      number: 42,
      headCommit: validSha,
      state: "merged",
    },
  });

  test("validates repositories, SHAs, digests, distinct paths, and test counts with exact parity", () => {
    const ok = returnBrief(baseInput());
    expect(ok.source).toBe("manaflow-ai/cmux @ 0123456789ab");
    expect(ok.items.find((i) => i.id === "changes")?.detail).toContain("2 path(s)");
    expect(ok.items.find((i) => i.id === "checks")?.level).toBe("verified");
    expect(ok.items.find((i) => i.id === "checks")?.href).toBe("https://github.com/manaflow-ai/cmux/actions/runs/55");
    expect(ok.items.find((i) => i.id === "artifact")?.level).toBe("verified");
    expect(ok.items.find((i) => i.id === "approvals")?.level).toBe("verified");
    expect(ok.items.find((i) => i.id === "pull-request")?.level).toBe("verified");
    expect(ok.items.find((i) => i.id === "pull-request")?.detail).toBe("GitHub reports merged");

    // Invalid SHA (uppercase), invalid repo (double slash / bad char), invalid digest (63 chars)
    const bad = baseInput();
    bad.commit = validSha.toUpperCase();
    bad.repository = "a/b/c";
    bad.artifact!.digest = "sha256:" + "a".repeat(63);
    bad.artifact!.readbackDigest = bad.artifact!.digest;
    bad.observed.changedPaths = ["x.ts", "y.ts", "z.ts", "x.ts"];
    const badOut = returnBrief(bad);
    expect(badOut.source).toBe("Source revision unverified");
    expect(badOut.items.find((i) => i.id === "changes")?.detail).toContain("3 path(s)");
    expect(badOut.items.find((i) => i.id === "checks")?.level).toBe("stale");
    expect(badOut.items.find((i) => i.id === "artifact")?.level).toBe("failed");
    expect(badOut.items.find((i) => i.id === "pull-request")?.href).toBeUndefined();
  });
});

describe("wave64b: scrollCoordinates", () => {
  test("caches thread element lookup on real DOM and invalidates when thread is replaced", () => {
    const win = new Window();
    const doc = win.document;
    const scroller = doc.createElement("div");
    scroller.className = "acpmux-scroll";
    const spacer = doc.createElement("div");
    spacer.className = "acpmux-spacer";
    const thread1 = doc.createElement("div");
    thread1.className = "acpmux-thread";
    spacer.appendChild(thread1);
    scroller.appendChild(spacer);
    doc.body.appendChild(scroller);

    let queryCalls = 0;
    const origQuery = scroller.querySelector.bind(scroller);
    scroller.querySelector = ((sel: string) => {
      queryCalls += 1;
      return origQuery(sel);
    }) as typeof scroller.querySelector;

    const node = scroller as unknown as ScrollCoordinateNode;
    node.scrollTop = 200;

    expect(retainScrollOrigin(node, 199.75)).toBe(0.25);
    expect(thread1.style.getPropertyValue(SCROLL_ORIGIN_PROPERTY)).toBe("0.25px");
    expect(queryCalls).toBe(1);

    // Subsequent updates hit cache with zero extra querySelector calls
    expect(retainScrollOrigin(node, 199.5)).toBe(0.5);
    expect(thread1.style.getPropertyValue(SCROLL_ORIGIN_PROPERTY)).toBe("0.5px");
    expect(queryCalls).toBe(1);
    expect(layoutScrollTop(node)).toBe(199.5);
    expect(physicalScrollTop(node, 199.5)).toBe(200);

    // Clear also uses cached thread
    clearScrollOrigin(node);
    expect(scrollOrigin(node)).toBe(0);
    expect(thread1.style.getPropertyValue(SCROLL_ORIGIN_PROPERTY)).toBe("");
    expect(queryCalls).toBe(1);

    // Detaching thread1 and mounting thread2 invalidates cache automatically
    spacer.removeChild(thread1);
    const thread2 = doc.createElement("div");
    thread2.className = "acpmux-thread";
    spacer.appendChild(thread2);

    expect(retainScrollOrigin(node, 199.25)).toBe(0.75);
    expect(queryCalls).toBe(2);
    expect(thread2.style.getPropertyValue(SCROLL_ORIGIN_PROPERTY)).toBe("0.75px");
  });
});

describe("wave64b: openBreakpoint", () => {
  test("ChatRows and ChatDrawn preserve exact LRU eviction and repeat-key fast paths", () => {
    const rows = new ChatRows(3);
    rows.add("a");
    rows.add("a"); // #last fast path
    rows.add("b");
    rows.add("c");
    rows.add("a"); // refresh existing non-last -> order is b, c, a
    rows.add("d"); // evicts b
    expect(rows.size).toBe(3);
    expect(rows.has("b")).toBe(false);
    expect(rows.has("a")).toBe(true);
    expect(rows.has("c")).toBe(true);
    expect(rows.has("d")).toBe(true);

    const zero = new ChatRows(0);
    zero.add("x");
    expect(zero.size).toBe(0);

    const page = new ChatDrawn(2, 10);
    const s1 = page.open("s1");
    s1.add("r1");
    expect(page.open("s1")).toBe(s1);
    page.open("s2").add("r2");
    page.open("s1"); // refresh s1 -> order is s2, s1
    page.open("s3").add("r3"); // evicts s2
    expect(page.drewAny("s1")).toBe(true);
    expect(page.drewAny("s2")).toBe(false);
    expect(page.drewAny("s3")).toBe(true);

    expect(drawnKey({ id: "live", at: 100, below: true })).toBe("live@100");
    expect(drawnKey({ id: "pm", at: 0, below: false, kind: PENDING_MESSAGES, frame: "f1" })).toBe("f1");
    expect(happenedAfterOpen({ id: "local-1", at: 99, below: false }, 100, 500)).toBe(false);
    expect(happenedAfterOpen({ id: "local", at: 99, below: false }, 100, 500)).toBe(true);
    expect(happenedAfterOpen({ id: "row-1", at: 99, below: false }, 100, 500)).toBe(true);
  });
});

describe("wave64b: shareNudgeModel", () => {
  const ctx: ShareNudgeContext = { nativeHost: true, quick: false, subagentPane: false, tipsOn: true };
  const completedRows = [{ id: "ts1", kind: "turnSummary", status: "completed" }] as AcpmuxRow[];

  test("zero-alloc sole/multiple own-chat detection matches ownChats across large session lists", () => {
    const noise = Array.from({ length: 120 }, (_, i) => ({
      sessionId: `noise-${i}`,
      side: i % 3 === 0,
      spawnedBy: i % 3 === 1 ? "parent" : undefined,
      chiefChild: i % 3 === 2,
    })) as AcpmuxSessionEntry[];
    const soleChat: AcpmuxSessionEntry = { sessionId: "mine-1" } as AcpmuxSessionEntry;
    const secondChat: AcpmuxSessionEntry = { sessionId: "mine-2" } as AcpmuxSessionEntry;

    const withOne = [...noise.slice(0, 50), soleChat, ...noise.slice(50)];
    expect(ownChats(withOne).map((s) => s.sessionId)).toEqual(["mine-1"]);

    const chatOne: ShareNudgeChat = {
      sessionId: "mine-1",
      origin: "local",
      listedSessions: true,
      sessions: withOne,
      rows: completedRows,
    };
    expect(shareNudgeBlocked(chatOne, ctx)).toBeUndefined();
    expect(shareNudgeBlocked({ ...chatOne, sessionId: "other" }, ctx)).toBe("not-first-chat");
    expect(shareNudgeBlocked({ ...chatOne, sessions: [...withOne, secondChat] }, ctx)).toBe("not-first-chat");
    expect(firstReplyCompleted(completedRows)).toBe(true);
    expect(firstReplyCompleted([...completedRows, ...completedRows])).toBe(false);
  });
});

describe("wave64b: teamDirectoryModel", () => {
  test("zero-alloc fast paths and copy-on-write normalization preserve exact semantics", () => {
    expect(directoryReason({ code: -32602, data: { reason: "team_messaging_disabled" } })).toBe("off");
    expect(directoryReason({ code: -32602, data: { reason: "toString" } })).toBe("failed");
    expect(directoryReason({ code: -32602, data: { reason: "constructor" } })).toBe("failed");
    expect(directoryReason(new Error("Team Messaging Is Off"))).toBe("off");
    expect(directoryReason(new Error("short"))).toBe("failed");

    const wellFormedSpace = {
      id: "sp1",
      title: "Core",
      kind: "project",
      unread: 0,
      open: 1,
      people: [],
      agents: [],
    };
    const rawSpaces = [wellFormedSpace];
    const navFast = readNavigator({ teams: [], spaces: rawSpaces, hits: [] });
    expect(navFast?.spaces).toBe(rawSpaces);

    const partialNav = readNavigator({
      spaces: [wellFormedSpace, { id: "sp2", title: "Infra", kind: "project", unread: 0, open: 0 }],
    });
    expect(partialNav?.spaces.length).toBe(2);
    expect(partialNav?.spaces[0]).toBe(wellFormedSpace);
    expect(partialNav?.spaces[1]?.people).toEqual([]);
    expect(partialNav?.spaces[1]?.agents).toEqual([]);

    const fullInfo = {
      session: { kind: "session", source: "cmux", id: "s1" },
      teamName: "Core",
      standing: "member",
      people: [],
      agents: [],
      threads: [],
      rfds: [],
      actions: [],
    };
    expect(readSessionInfo(fullInfo)).toBe(fullInfo);
    expect(readSessionInfo({ session: { kind: "session", source: "cmux", id: "s2" } })?.actions).toEqual([]);
    expect(readPicked({ candidates: [] })).toEqual({ resolved: [], candidates: [] });
  });
});
