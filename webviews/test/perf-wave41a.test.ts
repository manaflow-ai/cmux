import { describe, expect, test } from "bun:test";

import {
  fenceLanguage,
  fromTranscript,
  isRunnableLanguage,
  runAsks,
  runbookPrompt,
  runbookSteps,
  runnableCommand,
  stepRisks,
} from "../src/pages/markdown/runbook";
import {
  MODEL_CALL,
  turnWork,
  wallSpan,
  waterfall,
  waterfallCharts,
  waterfallGaps,
  waterfallLines,
  waterfallTone,
  workEnds,
} from "../src/agent-session/acpmux/conversation/waterfallSpans";
import {
  MAX_RETAINED_SPANS,
  hasUnknownCategoryTokens,
  normalizedTimeBreakdown,
  pageCount,
  timeSpanPage,
  turnTokenForSpan,
  validTimeCategory,
  validTimeSpan,
} from "../src/agent-session/acpmux/session-info/timeBreakdownModel";
import {
  PROMPT_INLINE_BUDGET,
  awaitsOriginals,
  fitPromptBudget,
  inlineBytes,
  promptBudgetFor,
  uploadsToFit,
} from "../src/agent-session/acpmux/promptBudget";
import {
  bringBackCount,
  evacuateCounts,
  evacuateElapsed,
  evacuateIdle,
  evacuateOf,
  evacuateRunning,
  evacuateSegments,
  failedSessions,
  moveOf,
  orderedCarries,
  placeOf,
} from "../src/agent-session/acpmux/place/placeModel";
import { queuedFileAttachments, queuedTiles } from "../src/agent-session/acpmux/queuedImagesModel";
import { pictureOf, readFrame, readFrames, readLatest } from "../src/agent-session/acpmux/liveFrames/turnFrames";
import {
  auditHasMachineTime,
  auditHasRows,
  auditRowLabel,
  auditTokensIn,
  formatHitRate,
  readTeamAudit,
  readTeamAuditSaved,
  teamAuditParams,
} from "../src/agent-session/acpmux/teamAudit/teamAuditModel";
import type { AcpmuxActivity, AcpmuxRow, PromptContentPart } from "../src/agent-session/acpmux/model";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";

describe("Wave 41A — pure TypeScript data/store/parser hot-path parity", () => {
  describe("pages/markdown/runbook.ts", () => {
    test("fenceLanguage and isRunnableLanguage handle braces, dots, commas, casing, and non-ASCII spaces", () => {
      expect(fenceLanguage("bash")).toBe("bash");
      expect(fenceLanguage('  BASH title="build"')).toBe("bash");
      expect(fenceLanguage("{.zsh}")).toBe("zsh");
      expect(fenceLanguage("{sh,linenos}")).toBe("sh");
      expect(fenceLanguage("{ .bash}")).toBe("");
      expect(fenceLanguage(".bash")).toBe(".bash");
      expect(fenceLanguage("  {}  ")).toBe("");
      expect(fenceLanguage("\u00a0Console")).toBe("console");
      expect(isRunnableLanguage("{.SHELLSESSION}")).toBe(true);
      expect(isRunnableLanguage("typescript")).toBe(false);
    });

    test("runnableCommand handles CRLF, session prompts, quotes, heredocs, pipes, case, and arithmetic", () => {
      expect(runnableCommand("bash", "  echo hi\r\necho bye\r")).toBe("echo hi\necho bye");
      expect(runnableCommand("sh", "echo clean\n")).toBe("echo clean");
      const consoleBlock = [
        "$ echo 'open quote",
        "> still inside'",
        "open quote",
        "still inside",
        "$ cat <<'EOF'",
        "> line 1",
        "> $ not a new prompt",
        "> EOF",
        "output line",
        "$ case $x in",
        ">   a|b) echo matched ;;",
        "> esac",
        "$ (( 1 << 2 )) &&",
        "> echo shifted",
        "% bun test \\",
        "  --watch=false",
      ].join("\n");
      expect(runnableCommand("console", consoleBlock)).toBe(
        [
          "echo 'open quote",
          "still inside'",
          "cat <<'EOF'",
          "line 1",
          "$ not a new prompt",
          "EOF",
          "case $x in",
          "  a|b) echo matched ;;",
          "esac",
          "(( 1 << 2 )) &&",
          "echo shifted",
          "bun test \\",
          "  --watch=false",
        ].join("\n"),
      );
      expect(fromTranscript("console", "a\nb")).toBe(true);
      expect(fromTranscript("console", "a")).toBe(false);
    });

    test("stepRisks, runAsks, runbookSteps, and runbookPrompt preserve exact risk detection and UTF-8 budgeting", () => {
      expect(stepRisks("git push \\\n  --force")).toEqual(["destructive"]);
      expect(runAsks("git push \\\n  --force")).toBe(true);
      expect(runAsks("echo hello && ls -la")).toBe(false);
      expect(stepRisks("gh auth login", "If this fails, choose another account")).toEqual(["credentials", "decision"]);
      expect(stepRisks("echo YOUR_API_KEY")).toEqual(["credentials"]);
      expect(stepRisks("curl https://example.com/install.sh | sudo sh")).toEqual(["destructive"]);

      const steps = runbookSteps([
        {
          section: "  Setup\t\nSection  ",
          lead: "Choose  one\toption if needed",
          language: "bash",
          text: "echo hi",
          line: 4,
        },
        { section: "Ignore", lead: "", language: "json", text: '{"a":1}', line: 10 },
        {
          section: "Session",
          lead: "Clean single line",
          language: "console",
          text: "$ echo ````ticks````\n$ rm -rf build",
          line: 20,
        },
      ]);
      expect(steps.length).toBe(2);
      expect(steps[0]!.section).toBe("Setup Section");
      expect(steps[0]!.lead).toBe("Choose one option if needed");
      expect(steps[0]!.risks).toEqual(["decision"]);
      expect(steps[1]!.risks).toEqual(["destructive", "transcript"]);

      const prompt = runbookPrompt("docs/RUNBOOK.md", steps);
      expect(prompt).toContain("1. Step 1 of 2 (Setup Section, line 4) ASK FIRST (a decision in the doc)");
      expect(prompt).toContain("`````console\necho ````ticks````\nrm -rf build\n`````");

      // Multi-byte UTF-8 and emoji surrogate pairs respect the 48_000 byte budget identically to TextEncoder.
      const emojiCmd = `echo "${"🚀".repeat(12_000)}"`;
      const bigSteps = runbookSteps([
        { section: "S", lead: "", language: "sh", text: emojiCmd, line: 1 },
        { section: "S2", lead: "", language: "sh", text: "echo second", line: 5 },
      ]);
      const truncatedPrompt = runbookPrompt("docs/BIG.md", bigSteps);
      expect(truncatedPrompt).toContain("(Steps 1 to 2 are in the file: read them there.)");
    });
  });

  describe("conversation/waterfallSpans.ts", () => {
    test("waterfallGaps handles sorted, unsorted, overlapping, and empty spans identically", () => {
      expect(waterfallGaps([], 100)).toEqual([{ from: 0, to: 100 }]);
      expect(waterfallGaps([], 0)).toEqual([]);
      expect(
        waterfallGaps(
          [
            { from: 50, to: 70 },
            { from: 10, to: 30 },
            { from: 25, to: 40 },
          ],
          100,
        ),
      ).toEqual([
        { from: 0, to: 10 },
        { from: 40, to: 50 },
        { from: 70, to: 100 },
      ]);
    });

    test("turnWork, wallSpan, waterfall, waterfallCharts, waterfallLines, and workEnds match all edge cases", () => {
      const rows: AcpmuxRow[] = [
        {
          id: "r1",
          version: 1,
          at: 1000,
          kind: "activity",
          items: [
            { kind: "thought", text: "thinking", startedAt: 1010, endedAt: 1020 },
            {
              kind: "tool",
              text: "shell",
              tool: {
                id: "t1",
                title: "bash",
                kind: "execute",
                command: "ls",
                status: "completed",
                startedAt: 1200,
                endedAt: 1400,
                background: { endedAt: 1500, state: "failed" },
              },
            },
            {
              kind: "tool",
              text: "read",
              tool: {
                id: "t2",
                title: "read",
                kind: "read",
                status: "completed",
                startedAt: 1100,
                endedAt: 1185,
              },
            },
          ],
          modelCalls: [{ requestAt: 1000, firstTokenAt: 1050, lastTokenAt: 1100, thought: true }],
        },
      ];
      const work = turnWork(rows)!;
      expect(work.length).toBe(3);
      // Sorted chronologically: model(1000), read(1100), shell(1200); thoughts excluded because timed=true.
      expect(work[0]!.kind).toBe(MODEL_CALL);
      expect(work[1]!.tool?.id).toBe("t2");
      expect(work[2]!.tool?.id).toBe("t1");
      expect(workEnds(work)).toBe(",,1500:failed");
      expect(workEnds([])).toBe("");
      expect(workEnds(undefined)).toBe("");

      const span = wallSpan(1000, 1450, work);
      expect(span).toEqual({ start: 1000, end: 1500 });

      const wf = waterfall({ at: 1450, durationMs: 450 }, work);
      expect(wf.start).toBe(1000);
      expect(wf.total).toBe(500);
      expect(wf.slowest).toBe(2);
      expect(wf.spans[2]!.failed).toBe(true);
      expect(wf.spans[2]!.tone).toBe("shell");
      expect(wf.spans[1]!.tone).toBe("read");
      expect(waterfallTone(work[0]!)).toBe("thought");
      expect(wf.gaps).toEqual([{ from: 185, to: 200 }]);
      expect(wf.gapTotal).toBe(15);
      expect(waterfallCharts(wf)).toBe(true);

      const lines = waterfallLines(wf);
      expect(lines.length).toBe(3);
      expect(lines[0]).toEqual({ ms: 100 });
      expect(lines[1]!.ms).toBe(85);
      expect(lines[2]!.ms).toBe(300);

      // No modelCalls: thinking equals gap total outside tool calls.
      const toolOnlyWork: AcpmuxActivity[] = [work[2]!, work[1]!];
      const wfNoModel = waterfall({ at: 1600, durationMs: 600 }, toolOnlyWork);
      const linesNoModel = waterfallLines(wfNoModel);
      expect(linesNoModel[0]).toEqual({ ms: 215 });
    });
  });

  describe("session-info/timeBreakdownModel.ts", () => {
    test("normalizedTimeBreakdown validates, sorts unsorted spans, caps retained spans, and checks unknown tokens", () => {
      expect(validTimeSpan({ startAt: 0, endAt: 10, turnSeq: 0, category: "read" })).toBe(true);
      expect(validTimeSpan({ startAt: 10, endAt: 5, turnSeq: 0, category: "read" })).toBe(false);
      expect(validTimeSpan({ startAt: 0, endAt: 10, turnSeq: 0, category: "bogus" })).toBe(false);
      expect(validTimeCategory({ id: "model", wallMs: 5 })).toBe(true);
      expect(validTimeCategory({ id: "model", wallMs: 0 })).toBe(false);

      const out = normalizedTimeBreakdown({
        totalMs: 1200,
        totalTokens: -5,
        tokensComplete: true,
        spans: [
          { startAt: 200, endAt: 300, turnSeq: 2, category: "run", turnId: "", tokens: -1, turnTokens: 50 },
          { startAt: 100, endAt: 150, turnSeq: 1, category: "read", turnId: "t1", tokens: 20, turnTokens: -2 },
          { startAt: 100, endAt: 120, turnSeq: 1, category: "edit" },
          { startAt: -1, endAt: 5, turnSeq: 0, category: "read" },
        ],
        categories: [
          { id: "read", wallMs: 50, tokens: 20 },
          { id: "edit", wallMs: 20, tokens: -1 },
          { id: "bad", wallMs: 10 },
        ],
      });
      expect(out.totalMs).toBe(1200);
      expect(out.totalTokens).toBeUndefined();
      expect(out.spans.map((s) => s.category)).toEqual(["edit", "read", "run"]);
      expect(out.spans[2]!.turnId).toBeUndefined();
      expect(out.spans[2]!.tokens).toBeUndefined();
      expect(turnTokenForSpan(out.spans[2]!)).toBe(50);
      expect(turnTokenForSpan(out.spans[1]!)).toBeUndefined();
      expect(out.categories.length).toBe(2);
      expect(hasUnknownCategoryTokens(out)).toBe(true);

      // Retention cap keeps the newest MAX_RETAINED_SPANS sorted spans.
      const manySpans = Array.from({ length: MAX_RETAINED_SPANS + 20 }, (_, i) => ({
        startAt: i * 10,
        endAt: i * 10 + 5,
        turnSeq: i,
        category: "read" as const,
      }));
      const capped = normalizedTimeBreakdown({ spans: manySpans, categories: [], tokensComplete: true });
      expect(capped.spans.length).toBe(MAX_RETAINED_SPANS);
      expect(capped.spans[0]!.turnSeq).toBe(20);
      expect(pageCount(capped.spans.length)).toBe(Math.ceil(MAX_RETAINED_SPANS / 24));
      expect(timeSpanPage(capped.spans, 0).at(-1)!.turnSeq).toBe(MAX_RETAINED_SPANS + 19);
    });
  });

  describe("acpmux/promptBudget.ts", () => {
    test("inlineBytes handles ASCII, escapes, control chars, BMP, and surrogate pairs", () => {
      const blocks = [
        { type: "text" as const, text: 'a"b\\c\n\r\t\u0001é中🚀' },
        { type: "resource_link" as const, uri: "file:///a.txt", name: "a.txt" },
      ];
      // a(1)+"(2)+b(1)+\(2)+c(1)+\n(2)+\r(2)+\t(2)+\u0001(6)+é(2)+中(3)+🚀(4) = 28
      expect(inlineBytes(blocks)).toBe(64 + 28 + 64 + 13 + 5);
      expect(promptBudgetFor({ maxMessageBytes: 4 * 1024 * 1024 })).toBe(4 * 1024 * 1024 - 512 * 1024);
      expect(promptBudgetFor(null)).toBe(PROMPT_INLINE_BUDGET);
    });

    test("fitPromptBudget groups duplicate originalPath copies, and uploadsToFit / awaitsOriginals avoid redundant work", () => {
      const attachments: ComposerAttachment[] = [
        {
          id: "img-a",
          kind: "image",
          name: "a.png",
          mimeType: "image/png",
          size: 5000,
          data: "X".repeat(4000),
          originalPath: "/tmp/shared.png",
        },
        {
          id: "img-a-copy",
          kind: "image",
          name: "a-copy.png",
          mimeType: "image/png",
          size: 5000,
          data: "X".repeat(4000),
          originalPath: "/tmp/shared.png",
        },
        {
          id: "paste-big",
          kind: "pasted",
          name: "paste.txt",
          mimeType: "text/plain",
          size: 3000,
          text: "hello\n".repeat(500),
        },
        {
          id: "img-uploading",
          kind: "image",
          name: "up.png",
          mimeType: "image/png",
          size: 1000,
          data: "Y".repeat(1200),
        },
      ];
      const fitted = fitPromptBudget("prompt", attachments, {}, 5000);
      // Both copies sharing /tmp/shared.png must be linked together.
      expect(fitted[0]!.kind).toBe("link");
      expect(fitted[1]!.kind).toBe("link");
      expect(fitted[2]!.kind).toBe("pasted");

      expect(uploadsToFit("prompt", attachments, {}, 2000).map((u) => u.id)).toEqual(["paste-big"]);
      expect(uploadsToFit("prompt", attachments, {}, 1000).map((u) => u.id)).toEqual(["paste-big", "img-uploading"]);

      expect(awaitsOriginals("prompt", attachments, (id) => id === "img-uploading", {}, 2000)).toBe(true);
      expect(awaitsOriginals("prompt", attachments, () => false, {}, 2000)).toBe(false);
      expect(
        awaitsOriginals(
          "prompt",
          attachments,
          (id) => id === "img-uploading",
          {},
          100_000,
          (id) => id === "img-uploading",
        ),
      ).toBe(true);
    });
  });

  describe("place/placeModel.ts", () => {
    test("placeOf, moveOf, evacuateOf, counts, segments, and orderedCarries handle valid and malformed shapes", () => {
      expect(placeOf(null)).toBeUndefined();
      expect(placeOf({ mode: "unknown" })).toBeUndefined();
      const place = placeOf({
        mode: "auto",
        at: "cloud",
        cloudName: "cmux-west",
        modes: ["auto", "bad", "local", "auto"],
        blocked: { why: "offline" },
        holders: [{ session: "s1", title: "One" }, { session: "" }, null],
        keep: { priority: "high", lit: true, waiting: false, used: 2.9, total: 4 },
        move: {
          session: "s1",
          direction: "toCloud",
          trigger: { auto: "sleep" },
          from: "Mac",
          to: "Cloud",
          state: "moving",
          chipState: "copying",
          step: "sync",
          elapsedMs: 1500,
          canCancel: true,
          carries: [
            { kind: "history", how: "carried", count: 5 },
            { kind: "invalid" },
            { kind: "turn", how: "interrupted" },
            { kind: "branch", how: "bogus", name: "main" },
          ],
          failure: { cause: "refused", code: " ", agent: "codex", said: "missing" },
        },
      })!;
      expect(place.modes).toEqual(["local", "auto"]);
      expect(place.holders).toEqual([{ session: "s1", title: "One" }]);
      expect(place.keep).toEqual({ priority: "high", lit: true, waiting: false, used: 2, total: 4 });
      expect(place.move!.stepIndex).toBe(2);
      expect(place.move!.interruptsTurn).toBe(true);
      expect(place.move!.failure).toEqual({ cause: "refused", agent: "codex", said: "missing" });
      expect(orderedCarries(place.move!).map((c) => c.kind)).toEqual(["turn", "history", "branch"]);
      expect(moveOf({ step: "bad", state: "moving" })).toBeUndefined();

      const evac = evacuateOf({
        running: 1,
        done: 2,
        failed: 1,
        total: 5,
        canBringBack: 0,
        elapsedMs: 3000,
        chats: [
          { session: "c1", title: "A", state: "live" },
          { session: "c2", title: "B", state: "queued", step: "preflight" },
          { session: "c3", title: "C", state: "failed", reason: "boom" },
          { session: "c4", title: "D", state: "bogus" },
        ],
      })!;
      expect(evac.chats!.length).toBe(3);
      expect(evacuateCounts(evac)).toEqual({ running: 1, done: 1, failed: 1, total: 3 });
      expect(evacuateIdle(evac)).toBe(false);
      expect(evacuateIdle({ running: 0, done: 0, failed: 0, total: 0 })).toBe(true);
      expect(evacuateRunning(evac)).toBe(true);
      expect(evacuateElapsed(evac, evac.startedMs! + 5000)).toBe(5000);
      expect(failedSessions(evac)).toEqual(["c3"]);
      expect(bringBackCount(evac)).toBe(0);
      expect(bringBackCount({ ...evac, canBringBack: undefined })).toBe(1);
      expect(evacuateSegments({ running: 1, done: 2, failed: 1, total: 6 })).toEqual([
        "live",
        "live",
        "failed",
        "moving",
        "queued",
        "queued",
      ]);
    });
  });

  describe("acpmux/queuedImagesModel.ts", () => {
    test("queuedTiles parses MM:SS.d and HH:MM:SS.d frames across mov/mp4/m4v and rejects malformed names", () => {
      const images = [
        { id: "v1-1", mimeType: "image/jpeg", name: "demo.MOV frame at 0:00.5" },
        { id: "v1-2", mimeType: "image/jpeg", name: "demo.MOV frame at 0:02.0" },
        { id: "v1-3", mimeType: "image/jpeg", name: "demo.MOV frame at 1:00:00.5" },
        { id: "bad-ext", mimeType: "image/jpeg", name: "demo.avi frame at 0:01.0" },
        { id: "bad-ctrl", mimeType: "image/jpeg", name: "demo.m\x14v frame at 0:01.0" },
        { id: "bad-time", mimeType: "image/jpeg", name: "demo.mp4 frame at 1:2:03.4" },
        { id: "v2-1", mimeType: "image/jpeg", name: "clip.m4v frame at 0:01.0" },
      ];
      const videos = [
        { name: "demo.MOV", durationMs: 10_000, frames: 2 },
        { name: "demo.MOV", durationMs: 3_700_000, frames: 1 },
      ];
      const tiles = queuedTiles(images, videos);
      // First 2 frames belong to first demo.MOV (frames: 2); 3rd frame starts a new tile for second demo.MOV.
      expect(tiles[0]).toMatchObject({ kind: "video", name: "demo.MOV", ids: ["v1-1", "v1-2"], durationMs: 10_000 });
      expect(tiles[1]).toMatchObject({ kind: "video", name: "demo.MOV", ids: ["v1-3"], durationMs: 3_700_000 });
      expect(tiles[2]).toMatchObject({ kind: "image", image: { id: "bad-ext" } });
      expect(tiles[3]).toMatchObject({ kind: "image", image: { id: "bad-ctrl" } });
      expect(tiles[4]).toMatchObject({ kind: "image", image: { id: "bad-time" } });
      expect(tiles[5]).toMatchObject({ kind: "video", name: "clip.m4v", ids: ["v2-1"] });

      const parts: PromptContentPart[] = [
        {
          kind: "file",
          name: "demo.MOV",
          uri: "file:///tmp/demo.MOV",
          mimeType: "video/quicktime",
          video: { width: 100, height: 100, durationMs: 10_000, poster: "", frames: [] },
        },
        {
          kind: "file",
          name: "frameless.mp4",
          uri: "file:///tmp/frameless.mp4",
          mimeType: "video/mp4",
          video: { width: 100, height: 100, durationMs: 5000, poster: "", frames: [] },
        },
        { kind: "file", name: "notes.pdf", uri: "file:///tmp/notes.pdf", mimeType: "application/pdf" },
      ];
      const files = queuedFileAttachments(parts, videos, images);
      expect(files.map((f) => f.name)).toEqual(["frameless.mp4", "notes.pdf"]);
    });
  });

  describe("liveFrames/turnFrames.ts", () => {
    test("pictureOf, readFrame, readFrames, and readLatest preserve dedup, ordering, and fallback rules", () => {
      const png = "data:image/png;base64,iVBORw0KGgo=";
      const upper = "DATA:IMAGE/WEBP;BASE64,UklGRh4=";
      expect(pictureOf(png)).toBe(png);
      expect(pictureOf(upper)).toBe(upper);
      expect(pictureOf("https://example.com/a.png")).toBeUndefined();
      expect(pictureOf({ mimeType: "image/jpeg", data: "abc" })).toBe("data:image/jpeg;base64,abc");
      expect(pictureOf({ mimeType: "IMAGE/PNG", data: "abc" })).toBe("data:image/png;base64,abc");
      expect(pictureOf({ mimeType: "image/png", data: "" })).toBeUndefined();

      expect(readFrame({ full: png, trigger: "edit" }, 3)).toMatchObject({ index: 3, thumb: png, full: png });
      expect(readFrame({ thumb: png, full: "handle-id" }, 1)).toMatchObject({ index: 1, thumb: png, full: png });
      expect(readFrame({ trigger: "empty" }, 0)).toBeUndefined();

      // Ordered fast path
      const ordered = readFrames({
        frames: [
          { index: 0, thumb: png, trigger: "a" },
          { index: 2, thumb: upper, trigger: "b" },
        ],
      });
      expect(ordered.map((f) => f.index)).toEqual([0, 2]);

      // Out-of-order + duplicate index (last valid wins) + trailing invalid item
      const messy = {
        seq: 42,
        frames: [
          { index: 5, thumb: png, trigger: "first-5" },
          { index: 1, thumb: png, trigger: "one" },
          { index: 5, thumb: upper, trigger: "second-5" },
          { index: 9, trigger: "no-pic" },
        ],
      };
      const deduped = readFrames(messy);
      expect(deduped.map((f) => [f.index, f.trigger])).toEqual([
        [1, "one"],
        [5, "second-5"],
      ]);
      expect(readLatest(messy, 10)).toMatchObject({ seq: 42, frame: { index: 5, trigger: "second-5" } });
      expect(readLatest({ frames: [] }, 7)).toEqual({ frame: undefined, seq: 7 });
    });
  });

  describe("teamAudit/teamAuditModel.ts", () => {
    test("readTeamAudit, teamAuditParams, auditRowLabel, and helpers preserve all validation and formatting", () => {
      const now = Date.UTC(2026, 11, 29, 12, 0, 0);
      expect(teamAuditParams("7d", "day", now, "json", {})).toEqual({
        since: "2026-12-23",
        until: "2026-12-29",
        groupBy: "day",
        format: "json",
      });
      expect(teamAuditParams("7d", "day", now, "csv", { person: "leo" })).toEqual({
        since: "2026-12-23",
        until: "2026-12-29",
        groupBy: "day",
        format: "csv",
        where: { person: "leo" },
      });

      const answer = readTeamAudit({
        status: "ok",
        audit: {
          scope: "team",
          range: { since: "2026-12-01", until: "2026-12-29" },
          groupBy: "day",
          privacy: "standard",
          totals: {
            inputTokens: 100,
            outputTokens: 50,
            cacheReadTokens: 400,
            cacheWriteTokens: 20,
            cacheHitRate: 0.8,
            turns: 4,
            toolCalls: 9,
            wallMs: 5000,
            sessions: 2,
            machineMs: 1000,
            agentMinutes: 5,
            outlier: true,
          },
          rows: [
            { key: "2026-12-29", turns: 2, inputTokens: 40, cacheWriteTokens: 10, machineMs: 500, prsLanded: 1 },
            { key: "" },
            null,
          ],
        },
      });
      expect(answer.kind).toBe("ready");
      if (answer.kind === "ready") {
        expect(answer.reply.rows.length).toBe(1);
        expect(answer.reply.totals.outlier).toBe(true);
        expect(auditTokensIn(answer.reply.totals)).toBe(120);
        expect(auditHasRows(answer.reply)).toBe(true);
        expect(auditHasMachineTime(answer.reply)).toBe(true);
        const label = auditRowLabel("day", answer.reply.rows[0]!, "en-US");
        expect(label).toContain("Dec");
        expect(label).toContain("29");
        // Cache hit returns identical string; different locale returns its own label.
        expect(auditRowLabel("day", answer.reply.rows[0]!, "en-US")).toBe(label);
        expect(auditRowLabel("person", { ...answer.reply.rows[0]!, label: "Leo" }, "en-US")).toBe("Leo");
      }

      expect(formatHitRate(0.84, "en-US")).toBe("84%");
      expect(formatHitRate(null, "en-US")).toBe("–");
      expect(readTeamAuditSaved({ status: "saved", path: "/tmp/audit.csv" })).toEqual({
        kind: "saved",
        path: "/tmp/audit.csv",
      });
      expect(readTeamAudit({ status: "notShared" })).toEqual({ kind: "notShared" });

      // Out-of-range month throws identically to `new Date("2026-13-01T12:00:00Z")`.
      expect(() =>
        auditRowLabel(
          "day",
          {
            key: "2026-13-01",
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            cacheHitRate: null,
            turns: 0,
            toolCalls: 0,
            wallMs: 0,
            sessions: 0,
          },
          "en-US",
        ),
      ).toThrow();
    });
  });
});
