import { describe, expect, test } from "bun:test";
import { retainedFoldCover, type RetainedFoldPath } from "../src/agent-session/acpmux/conversation/retainedFoldCover";
import {
  foldMessageRuns,
  messageRunRowId,
  messageRunSummary,
} from "../src/agent-session/acpmux/conversation/messageRuns";
import {
  INPUT_GRACE_MS,
  RenderTally,
  SHIFT_PX,
  ShiftSampler,
  TOP_COMPONENTS,
} from "../src/agent-session/acpmux/renderCounts";
import {
  editHeld,
  heldQueueRows,
  wakingStartingSends,
  type TrustHeldPrompt,
} from "../src/agent-session/acpmux/trustHeld";
import { orderedChoiceValues } from "../src/pages/settings/editors/OrderedChoicesEditor";
import type { AcpmuxMessageRun, AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { Translate } from "../src/agent-session/acpmux/i18n";

const fakeNode = (label: string) => ({ label }) as unknown as HTMLElement;

describe("Wave 147 120Hz perf regressions", () => {
  describe("retainedFoldCover", () => {
    test("shared monotone clock clips mover against stationary obstacles and lower movers", () => {
      const staticTop = fakeNode("static-top");
      const moverA = fakeNode("mover-a");
      const moverB = fakeNode("mover-b");
      const groups: RetainedFoldPath[][] = [
        [
          {
            node: staticTop,
            from: 0,
            to: 0,
            height: 40,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "move",
            clip: [],
            movable: false,
          },
        ],
        [
          {
            node: moverA,
            from: 20,
            to: 40,
            height: 50,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "move",
            clip: [{ clipPath: "inset(0px 0px 0px 0px)" }, { clipPath: "inset(0px 0px 0px 0px)" }],
            movable: true,
          },
        ],
        [
          {
            node: moverB,
            from: 60,
            to: 90,
            height: 50,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "move",
            clip: [],
            movable: true,
          },
        ],
      ];
      const cover = retainedFoldCover(groups);
      const envA = cover.get(moverA);
      expect(envA).toBeDefined();
      expect(envA!.easing).toBe("ease-out");
      expect(envA!.duration).toBe(200);
      // At start: top overlaps staticTop (bottom 40 vs from 20 -> 20px), bottom overlaps moverB (70 vs 60 -> 10px).
      expect(envA!.frames[0]!.clipPath).toBe("inset(20px -4096px 10px -4096px)");
      expect(envA!.frames[1]!.clipPath).toBe("inset(0px -4096px 0px -4096px)");
      expect(cover.has(moverB)).toBe(false);
    });

    test("subdivision handles overshooting cubic-bezier, CSS linear(), duplicate bottoms, snapshots, and same-group statics", () => {
      const staticSameGroup = fakeNode("static-same");
      const snapSameGroup = fakeNode("snap-same");
      const overshootMover = fakeNode("overshoot");
      const linearMover = fakeNode("linear-mover");
      const fallbackLinearMover = fakeNode("fallback-linear");
      const groups: RetainedFoldPath[][] = [
        [
          {
            node: staticSameGroup,
            from: 0,
            to: 0,
            height: 50,
            delay: 0,
            ms: 200,
            easing: "linear",
            mode: "move",
            clip: [],
            movable: false,
          },
          {
            node: snapSameGroup,
            from: 0,
            to: 0,
            height: 30,
            delay: 0,
            ms: 100,
            easing: "linear",
            mode: "start",
            clip: [{ clipPath: "inset(4px)" }],
            movable: true,
            snapshot: true,
          },
        ],
        [
          {
            node: overshootMover,
            from: 40,
            to: 100,
            height: 40,
            delay: 0,
            ms: 200,
            easing: "cubic-bezier(0.2, 1.4, 0.3, 1.2)",
            mode: "move",
            clip: [
              { offset: 0, clipPath: "inset(2px 0px 4px 0px)" },
              { offset: 1, clipPath: "inset(0px 0px 0px 0px)" },
            ],
            movable: true,
          },
        ],
        [
          {
            node: linearMover,
            from: 80,
            to: 140,
            height: 40,
            delay: 20,
            ms: 180,
            easing: "linear(0, 0.5 40%, 1.15 75%, 1)",
            mode: "move",
            clip: [],
            movable: true,
          },
        ],
        [
          {
            node: fallbackLinearMover,
            from: 80,
            to: 140,
            height: 40,
            delay: 20,
            ms: 180,
            easing: "linear(0 10px, 1.2 20px)",
            mode: "move",
            clip: [],
            movable: true,
          },
        ],
      ];
      const cover = retainedFoldCover(groups);
      // Same-group static row never clips its own snapshot, so snapSameGroup has no top overlap with staticSameGroup.
      expect(cover.has(snapSameGroup)).toBe(false);
      // Overshooting mover overlaps staticSameGroup at start (40 < 50) and overlaps linearMover below.
      const envOvershoot = cover.get(overshootMover);
      expect(envOvershoot).toBeDefined();
      expect(envOvershoot!.easing).toBe("linear");
      expect(envOvershoot!.frames.length).toBe(34);
      expect(envOvershoot!.frames[envOvershoot!.frames.length - 1]!.clipPath).toBe("inset(0px -4096px 0px -4096px)");
      // Both linear() movers have valid coverage without throwing on duplicate bottom coordinates.
      expect(cover.has(linearMover)).toBe(true);
    });
  });

  describe("messageRuns", () => {
    const t: Translate = (key, vars) => {
      switch (key) {
        case "messageRun.sent.one":
          return "sent a message";
        case "messageRun.sent.other":
          return `sent ${vars?.n} messages`;
        case "messageRun.received.one":
          return "received a message";
        case "messageRun.received.other":
          return `received ${vars?.n} messages`;
        case "toolRun.separator":
          return ", ";
        case "toolRun.ran.one":
          return "ran a command";
        case "toolRun.ran.other":
          return `ran ${vars?.n} commands`;
        case "toolRun.read.one":
          return "read a file";
        case "toolRun.read.other":
          return `read ${vars?.n} files`;
        default:
          return String(key);
      }
    };

    const cmdWork = [
      {
        kind: "tool",
        text: "ls",
        tool: { id: "c1", kind: "execute", title: "ls", status: "completed", command: "ls" },
      },
      {
        kind: "tool",
        text: "Read a.ts",
        tool: { id: "c2", kind: "read", title: "Read a.ts", status: "completed", locations: [{ path: "a.ts" }] },
      },
    ] as unknown as AcpmuxMessageRun["work"];

    test("messageRunSummary preserves explicit order and legacy fallback order", () => {
      const orderedRun: AcpmuxMessageRun = {
        sent: 2,
        received: 1,
        work: cmdWork,
        failed: 0,
        running: false,
        order: ["received", "ran"],
        rows: ["r1", "r2"],
        messages: ["m1"],
      };
      // Explicit order puts received, then command; remaining fall back in legacy order: sent, then remaining work (read).
      expect(messageRunSummary(t, orderedRun)).toBe("Received a message, ran a command, sent 2 messages, read a file");

      const legacyRun: AcpmuxMessageRun = {
        sent: 1,
        received: 3,
        work: cmdWork,
        failed: 0,
        running: false,
        rows: ["r1", "r2"],
        messages: ["m1", "m2", "m3"],
      };
      // Without order: sent, then work categories, then received.
      expect(messageRunSummary(t, legacyRun)).toBe("Sent a message, ran a command, read a file, received 3 messages");
    });

    test("foldMessageRuns deduplicates multi-thread inbox notices, expands by inner row id, and keeps live trailing run open", () => {
      const sentRow = (id: string): AcpmuxRow =>
        ({
          id,
          version: 1,
          at: 100,
          kind: "activity",
          foldRun: true,
          toolCount: 1,
          items: [
            {
              kind: "tool",
              text: "SendMessage",
              tool: {
                id: `${id}-call`,
                kind: "other",
                title: "SendMessage",
                status: "completed",
                inputSummary: JSON.stringify({ to: "worker", message: "ping" }),
              },
            },
          ],
        }) as unknown as AcpmuxRow;

      const multiThreadInbox = (id: string): AcpmuxRow =>
        ({
          id,
          version: 1,
          at: 110,
          kind: "user",
          text: "",
          continues: true,
          incoming: {
            kind: "inbox",
            notice: {
              threads: [
                { from: "a", promptIds: ["p1", "p2"], count: 2 },
                { from: "b", promptIds: ["p2", "p3"], count: 2 },
              ],
            },
          },
        }) as unknown as AcpmuxRow;

      const proseRow: AcpmuxRow = { id: "asst-1", version: 1, at: 120, kind: "assistant", text: "Done." };
      const rows = [sentRow("s1"), multiThreadInbox("in1"), proseRow, sentRow("s2"), multiThreadInbox("in2")];

      // live=true: first run before prose folds (deduping p2 -> 3 received), trailing run after prose stays unfolded.
      const foldedLive = foldMessageRuns(rows, new Set(), true);
      expect(foldedLive.length).toBe(4);
      expect(foldedLive[0]!.kind).toBe("messageRun");
      expect(foldedLive[0]!.messageRun!.received).toBe(3);
      expect(foldedLive[0]!.messageRun!.sent).toBe(1);
      expect(foldedLive[1]!.id).toBe("asst-1");
      expect(foldedLive[2]!.id).toBe("s2");
      expect(foldedLive[3]!.id).toBe("in2");

      // Expanding by a non-first member row id opens the run and emits its line + members.
      const expanded = foldMessageRuns(rows, new Set([messageRunRowId("in1")]), true);
      expect(expanded[0]!.kind).toBe("messageRun");
      expect(expanded[0]!.foldOpen).toBe(true);
      expect(expanded[0]!.id).toBe(messageRunRowId("in1"));
      expect(expanded[1]!.id).toBe("s1");
      expect(expanded[2]!.id).toBe("in1");
    });
  });

  describe("renderCounts", () => {
    test("RenderTally reuses walkStack, trims firstClassToken, caps TOP_COMPONENTS, and sums other", () => {
      const tally = new RenderTally();
      // Build 25 distinct function components in a sibling chain.
      let head: {
        tag: number;
        type: unknown;
        elementType: unknown;
        flags: number;
        child: unknown;
        sibling: unknown;
        alternate: null;
        stateNode?: unknown;
      } | null = null;
      for (let i = 0; i < TOP_COMPONENTS + 5; i += 1) {
        const fn = Object.defineProperty(() => null, "name", { value: `Component_${i}` });
        head = { tag: 0, type: fn, elementType: fn, flags: 1, child: null, sibling: head, alternate: null };
      }
      // Also test minified component with leading/trailing whitespace class and blank class.
      function a() {}
      function b() {}
      const hostWithSpaces = {
        tag: 5,
        type: "div",
        elementType: "div",
        flags: 0,
        child: null,
        sibling: null,
        alternate: null,
        stateNode: { tagName: "DIV", getAttribute: () => "   acpmux-row\ttool  " },
      };
      const hostBlank = {
        tag: 5,
        type: "span",
        elementType: "span",
        flags: 0,
        child: null,
        sibling: null,
        alternate: null,
        stateNode: { tagName: "SPAN", getAttribute: () => "   " },
      };
      const miniA = {
        tag: 0,
        type: a,
        elementType: a,
        flags: 1,
        child: hostWithSpaces,
        sibling: head,
        alternate: null,
      };
      const miniB = { tag: 0, type: b, elementType: b, flags: 1, child: hostBlank, sibling: miniA, alternate: null };

      tally.commit({
        tag: 3,
        type: null,
        elementType: null,
        flags: 0,
        child: miniB,
        sibling: null,
        alternate: null,
      } as never);
      // Second commit exercises walkStack reuse.
      tally.commit({
        tag: 3,
        type: null,
        elementType: null,
        flags: 0,
        child: miniB,
        sibling: null,
        alternate: null,
      } as never);

      const report = tally.report();
      expect(report.commits).toBe(2);
      expect(report.top.length).toBe(TOP_COMPONENTS);
      // 27 components * 2 commits = 54 renders; top 20 have 40 renders -> other = 14.
      expect(report.renders).toBe(54);
      expect(report.other).toBe(14);
      // Verify minified names formatted cleanly in a separate small tally.
      const miniTally = new RenderTally();
      miniTally.commit({
        tag: 3,
        type: null,
        elementType: null,
        flags: 0,
        child: { ...miniB, sibling: { ...miniA, sibling: null } },
        sibling: null,
        alternate: null,
      } as never);
      const miniNames = miniTally
        .report()
        .top.map((r) => r.component)
        .sort();
      expect(miniNames).toEqual(["a <div.acpmux-row>", "b <span>"]);
    });

    test("ShiftSampler double-buffers frame maps without stale keys and caps top shifts at 10", () => {
      let now = 0;
      let positions: { key: string; what: string; top: number }[] = [];
      let inputListener: () => void = () => {};
      const sampler = new ShiftSampler({
        now: () => now,
        positions: () => positions,
        onInput(listener) {
          inputListener = listener;
          return () => {
            inputListener = () => {};
          };
        },
      });
      // Frame 0: 12 distinct elements
      positions = Array.from({ length: 12 }, (_, i) => ({ key: `row:${i}`, what: `kind-${i}`, top: i * 10 }));
      sampler.frame();
      // Frame 1: shift all 12 by SHIFT_PX + i, and drop row:0
      now = 16;
      positions = Array.from({ length: 11 }, (_, i) => ({
        key: `row:${i + 1}`,
        what: `kind-${i + 1}`,
        top: (i + 1) * 10 + SHIFT_PX + i,
      }));
      sampler.frame();
      // Frame 2: row:0 reappears far away — must NOT count as a shift because it wasn't in Frame 1!
      now = 32;
      positions = [{ key: "row:0", what: "kind-0", top: 500 }, ...positions];
      sampler.frame();
      // Frame 3: shift kind-1 again (now count=2) and trigger input grace on Frame 4
      now = 48;
      positions = positions.map((p) => (p.key === "row:1" ? { ...p, top: p.top + 30 } : p));
      sampler.frame();
      inputListener();
      now = 48 + INPUT_GRACE_MS - 1;
      positions = positions.map((p) => ({ ...p, top: p.top + 50 }));
      sampler.frame();

      const report = sampler.stop();
      expect(report.top.length).toBe(10);
      expect(report.top[0]).toEqual({ what: "kind-1", count: 2, max_px: 30 });
      expect(report.top.some((entry) => entry.what === "kind-0")).toBe(false);
    });
  });

  describe("trustHeld", () => {
    const mkEntry = (
      id: string,
      chat: string | undefined,
      cwd: string | undefined,
      waking?: true,
    ): TrustHeldPrompt => ({
      id,
      chat,
      cwd,
      text: `msg ${id}`,
      attachments: [
        { id: "img-1", kind: "image", name: "a.png", mimeType: "image/png", data: "x" },
        { id: "img-2", kind: "image", name: "b.png", mimeType: "image/png", data: "y" },
        { id: "file-1", kind: "file", name: "f.ts", path: "/f.ts" },
      ] as unknown as TrustHeldPrompt["attachments"],
      ticket: Promise.resolve(undefined),
      ...(waking ? { waking: true as const, at: 500 } : {}),
    });

    test("heldQueueRows, wakingStartingSends, and editHeld preserve exact semantics", () => {
      const held = [
        mkEntry("e1", "chat-a", "/a", true),
        mkEntry("e2", "chat-b", "/b", true),
        mkEntry("e3", undefined, "/new"),
        mkEntry("e4", "chat-a", "/a"),
      ];
      const rowsA = heldQueueRows(held, "chat-a", "/a");
      expect(rowsA.map((r) => r.id)).toEqual(["e1", "e4"]);
      expect(rowsA[0]!.waking).toBe(true);
      expect(rowsA[1]!.waking).toBeUndefined();

      const wakingA = wakingStartingSends(held, "chat-a", "/a");
      expect(wakingA.map((s) => s.id)).toEqual(["e1"]);
      expect(wakingA[0]!.at).toBe(500);

      // editHeld with empty images strips images, keeps non-image attachments.
      const stripped = editHeld(held, "e1", { op: "update", text: "updated", images: [] });
      expect(stripped[0]!.text).toBe("updated");
      expect(stripped[0]!.attachments.map((a) => a.id)).toEqual(["file-1"]);
      expect(stripped[1]).toBe(held[1]);

      // editHeld with specific image id keeps only that image + non-image attachments.
      const keptOne = editHeld(held, "e1", { op: "update", text: "kept", images: ["img-2"] });
      expect(keptOne[0]!.attachments.map((a) => a.id)).toEqual(["img-2", "file-1"]);

      // Non-update op returns shallow copy without mutating entries.
      const noop = editHeld(held, "e1", { op: "remove" } as never);
      expect(noop).not.toBe(held);
      expect(noop).toEqual(held);
    });
  });

  describe("orderedChoiceValues", () => {
    test("deduplicates stored choices, ignores unknown and non-string entries, and appends missing choices in schema order", () => {
      expect(orderedChoiceValues(["a", "b", "c", "d"], ["c", 42, null, "x", "a", "c"])).toEqual(["c", "a", "b", "d"]);
      expect(orderedChoiceValues(["a", "b"], undefined)).toEqual(["a", "b"]);
      expect(orderedChoiceValues([], ["a"])).toEqual([]);
    });
  });
});
