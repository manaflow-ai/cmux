import { describe, expect, test } from "bun:test";
import {
  withAnnotations,
  annotationNumberRuns,
  fittingAttachments,
  numberedAnnotations,
  parseAnnotatedPrompt,
  resetAnnotationStore,
  trackSentAnnotations,
  untrackSentAnnotations,
  viewerAnnotations,
  withoutAnnotationsRow,
} from "../src/agent-session/acpmux/annotations/annotationModel";
import {
  dragHasFiles,
  inlineToken,
  inlineTokenIds,
  linkAttachment,
  linkItems,
  orderedByMarks,
  orderedDraftParts,
  placeInline,
  withoutAttachedFileNotes,
  type ComposerAttachment,
} from "../src/agent-session/acpmux/attachments";
import { commandAction, commandGroupSaid, cleanCommand } from "../src/agent-session/acpmux/conversation/commandActions";
import { alongsideMove } from "../src/agent-session/acpmux/conversation/followChase";
import { matchSentImages } from "../src/agent-session/acpmux/conversation/imageEntries";
import { incomingPrompt, unsigned } from "../src/agent-session/acpmux/conversation/incomingMessage";
import { MOTION_MS } from "../src/motion/scale.generated";
import type { Translate } from "../src/agent-session/acpmux/i18n";

describe("Wave 160 120Hz perf regressions", () => {
  describe("annotationModel", () => {
    test("annotationNumberRuns deduplicates and merges consecutive ranges", () => {
      expect(annotationNumberRuns([])).toBe("");
      expect(annotationNumberRuns([3])).toBe("3");
      expect(annotationNumberRuns([5, 2, 3, 4, 2, 7, 8])).toBe("2\u20135, 7\u20138");
      expect(annotationNumberRuns([1, 3, 5])).toBe("1, 3, 5");
    });

    test("numberedAnnotations, trackSentAnnotations, untrackSentAnnotations, and viewerAnnotations", () => {
      resetAnnotationStore();
      const session = "wave160-sess";
      const a1 = {
        id: "a1",
        text: "first",
        source: { messageId: "m1", startOffset: 0, endOffset: 5 },
        where: { kind: "browser" as const, tab: "t1", url: "https://example.com", selector: "h1" },
      };
      const a2 = {
        id: "a2",
        text: "second",
        source: { messageId: "m1", startOffset: 6, endOffset: 12 },
      };
      trackSentAnnotations(session, [a1]);
      const numbered = numberedAnnotations([a1, a2], session, true);
      expect(numbered.map((item) => item.number)).toEqual([1, 2]);
      const viewer = viewerAnnotations({ annotations: [a1, a2] }, session);
      expect(viewer.length).toBe(1);
      expect(viewer[0]!.id).toBe("a1");
      expect(viewer[0]!.number).toBe(1);
      untrackSentAnnotations(session, [a1]);
      expect(numberedAnnotations([a2], session, true)[0]!.number).toBe(1);
      resetAnnotationStore();
    });

    test("fittingAttachments rejects duplicates and counts chars in single pass", () => {
      const existing = [
        { id: "f1", kind: "text" as const, name: "a.txt", mimeType: "text/plain", size: 5, text: "hello" },
      ];
      const incoming: ComposerAttachment[] = [
        { id: "f1", kind: "text", name: "a.txt", mimeType: "text/plain", size: 5, text: "hello" },
        { id: "f2", kind: "text", name: "b.txt", mimeType: "text/plain", size: 5, text: "world" },
      ];
      const result = fittingAttachments(existing, incoming);
      expect(result.kept.map((item) => item.id)).toEqual(["f2"]);
      expect(result.refused).toEqual(["a.txt"]);
      expect(result.reasons).toEqual(["duplicate"]);
    });

    test("parseAnnotatedPrompt and withoutAnnotationsRow strip trailing newline and shift paste ranges", () => {
      const block = withAnnotations("please apply\n", [
        { id: "a1", text: "fix this", source: { messageId: "m1", startOffset: 0, endOffset: 8 } },
      ]);
      const parsed = parseAnnotatedPrompt(block);
      expect(parsed?.request).toBe("please apply");
      expect(parsed?.annotations.length).toBe(1);
      const row = withoutAnnotationsRow({
        text: block,
        pasted: [{ start: parsed!.requestStart, end: parsed!.requestStart + 6 }],
        inlineParts: [{ kind: "text", text: block }],
      });
      expect(row.text).toBe("please apply");
      expect(row.pasted).toEqual([{ start: 0, end: 6 }]);
      expect(row.inlineParts).toEqual([{ kind: "text", text: "please apply" }]);
    });
  });

  describe("attachments", () => {
    const mkFile = (id: string, name: string, inline?: boolean): ComposerAttachment => ({
      id,
      kind: "text",
      name,
      mimeType: "text/plain",
      size: 4,
      text: "body",
      ...(inline ? { inline: true } : {}),
    });

    test("placeInline, inlineTokenIds, orderedByMarks, and orderedDraftParts preserve exact ordering", () => {
      const a = mkFile("a", "a.ts", true);
      const b = mkFile("b", "b.ts");
      const c = mkFile("c", "c.ts", true);
      const input = `Check ${inlineToken("c")} then ${inlineToken("a")}`;
      expect(inlineTokenIds(input, (id) => id === "a" || id === "c")).toEqual(["c", "a"]);

      const placed = placeInline(input, [a, b, c]);
      expect(placed.attachments.map((x) => [x.id, Boolean(x.inline)])).toEqual([
        ["c", true],
        ["a", true],
        ["b", false],
      ]);

      const reordered = orderedByMarks([a, b, c], ["c", "a"]);
      expect(reordered.map((x) => x.id)).toEqual(["c", "b", "a"]);
      expect(orderedByMarks(reordered, ["c", "a"])).toBe(reordered);

      const parts = orderedDraftParts(input, [a, b, c]);
      expect(parts.map((p) => (p.type === "text" ? p.text : `${p.attachment.id}:${Boolean(p.strip)}`))).toEqual([
        "Check ",
        "c:false",
        " then ",
        "a:false",
        "b:true",
      ]);
    });

    test("linkItems, linkAttachment, withoutAttachedFileNotes, and dragHasFiles", () => {
      expect(linkItems({ items: [{ path: "/tmp/dir", folder: true }, { path: "rel/no" }] })).toEqual([
        { path: "/tmp/dir", folder: true },
      ]);
      expect(linkAttachment("/Users/dev/project///", true)).toMatchObject({
        id: "link:/Users/dev/project",
        name: "project/",
        path: "/Users/dev/project",
      });
      expect(linkAttachment("///", true).path).toBe("/");
      expect(
        withoutAttachedFileNotes(
          "hi\n\n\nAttached file: foo.ts (text/plain, 12 bytes). Read the linked file with your tools.\n\n\nbye",
        ),
      ).toBe("hi\n\nbye");
      expect(dragHasFiles({ types: ["text/plain", "Files"] } as unknown as DataTransfer)).toBe(true);
      expect(dragHasFiles({ types: ["text/plain"] } as unknown as DataTransfer)).toBe(false);
      expect(dragHasFiles(null)).toBe(false);
    });
  });

  describe("commandActions", () => {
    const t: Translate = (key, vars) => {
      if (!vars) return key;
      return `${key}:${Object.entries(vars)
        .map(([k, v]) => `${k}=${v}`)
        .join(",")}`;
    };

    test("commandAction classifies git push, curl fetch, and sed print-only pipelines", () => {
      expect(commandAction("git push origin +refs/heads/main")).toMatchObject({
        key: "command.git.forcePushBranch",
        values: { branch: "main" },
      });
      expect(commandAction("curl -s https://example.com/api/v1/?token=1#top")).toMatchObject({
        key: "command.fetched",
        values: { url: "example.com/api/v1" },
      });
      expect(commandAction("sed -n '1,20p;30p' src/foo.ts")).toMatchObject({
        key: "command.read",
        values: { file: "foo.ts" },
      });
      expect(commandAction("sed -n '1,20p;30w out.txt' src/foo.ts")).toBeUndefined();
      expect(cleanCommand("make -j8 | sed -n '1,20p'")).toBe("make -j8");
    });

    test("commandGroupSaid summarizes repeated reads and matching bare actions without Set churn", () => {
      const reads = [
        { id: "1", title: "Bash", command: "cat a.ts", status: "completed" as const },
        { id: "2", title: "Bash", command: "cat b.ts", status: "completed" as const },
      ];
      expect(commandGroupSaid(t, reads, "action")).toBe("tools.read.other:n=2");

      const listings = [
        { id: "1", title: "Bash", command: "ls src", status: "completed" as const },
        { id: "2", title: "Bash", command: "ls test", status: "completed" as const },
      ];
      expect(commandGroupSaid(t, listings, "action")).toBe("commandGroup.twice:action=command.listedFiles");
    });
  });

  describe("followChase alongsideMove", () => {
    test("computes per-frame translate Y displacement without intermediate arrays", () => {
      expect(alongsideMove(undefined, 1 / 120)).toBe(0);
      const anim = {
        playState: "running",
        startTime: 0,
        effect: {
          getKeyframes: () => [{ translate: "0px 100px" }, { translate: "none" }],
          getTiming: () => ({ easing: "linear" }),
          getComputedTiming: () => ({ duration: MOTION_MS.standard, delay: 0, localTime: 90 }),
        },
      } as unknown as Animation;
      const dt = 0.018;
      // 18ms of 180ms linear over 100px span = 10px
      expect(alongsideMove([anim], dt)).toBeCloseTo(10, 4);
    });
  });

  describe("imageEntries matchSentImages", () => {
    test("matches unique sent candidates without filter array allocations", () => {
      const matches = matchSentImages(
        [
          { id: "sha-1", mimeType: "image/png", name: "a.png" },
          { id: "sha-2", mimeType: "image/jpeg", name: "b.jpg" },
        ],
        [
          { mimeType: "image/jpeg", name: "b.jpg", src: "data:image/jpeg;base64,BBB" },
          { mimeType: "image/png", name: "a.png", src: "data:image/png;base64,AAA" },
        ],
      );
      expect(matches).toEqual([
        { src: "data:image/png;base64,AAA", sent: 1 },
        { src: "data:image/jpeg;base64,BBB", sent: 0 },
      ]);
    });
  });

  describe("incomingMessage", () => {
    test("strips acp: prefix on session_message provenance and handles inbox trailing period", () => {
      const msg = incomingPrompt("hello from peer", {
        _meta: {
          provenance: {
            kind: "session_message",
            from: "acp:worker-42",
            fromShortName: "worker-42",
          },
        },
      });
      expect(msg?.kind).toBe("message");
      if (msg?.kind === "message") {
        expect(msg.message.sessionId).toBe("worker-42");
      }

      expect(unsigned("worker: hello", "node-1/worker")).toBe("hello");
      const inbox = incomingPrompt("[inbox] New messages from other agents.\nBody line", {
        client: "adopt",
      });
      expect(inbox?.kind).toBe("message");
      if (inbox?.kind === "message") {
        expect(inbox.message.name).toBe("inbox");
        expect(inbox.message.notice?.title).toBe("New messages from other agents");
        expect(inbox.message.text).toBe("Body line");
      }
    });
  });
});
