import { describe, expect, test } from "bun:test";
import {
  canResendAttachments,
  normalizePromptContentPart,
  recordedPromptParts,
  restoreInline,
} from "../src/agent-session/acpmux/inlinePrompt";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import { outputLinks } from "../src/agent-session/acpmux/session-info/outputsSectionModel";
import { moveOrder, pinnedReference } from "../src/pages/settings/looksGallery";
import type { AcpmuxRow, PromptContentPart } from "../src/agent-session/acpmux/model";
import type { LookConsentCard } from "../src/pages/settings/ops";

describe("Wave 149 120Hz perf regressions", () => {
  describe("inlinePrompt", () => {
    test("normalizePromptContentPart validates attachment kinds via ATTACHMENT_KINDS set", () => {
      expect(normalizePromptContentPart({ kind: "resource_link", name: "a.ts", uri: "file:///a.ts" })).toMatchObject({
        kind: "file",
        name: "a.ts",
        uri: "file:///a.ts",
      });
      expect(normalizePromptContentPart({ kind: "unknown_kind", name: "x" })).toBeUndefined();
      expect(normalizePromptContentPart({ kind: "text", text: "hi", pasted: true })).toMatchObject({
        kind: "pasted",
        text: "hi",
      });
    });

    test("recordedPromptParts pairs known files by first matching URI and copies companionOf", () => {
      const known: PromptContentPart[] = [
        {
          kind: "file",
          name: "clip.mp4",
          uri: "file:///clip.mp4",
          video: { width: 1280, height: 720, durationMs: 4000, poster: "data:image/jpeg;base64,AAAA", frames: [] },
          companionOf: 0,
          placed: true,
        },
        {
          kind: "file",
          name: "clip-dup.mp4",
          uri: "file:///clip.mp4",
          video: { width: 640, height: 360, durationMs: 1000, poster: "data:image/jpeg;base64,BBBB", frames: [] },
        },
      ];
      const echoed = recordedPromptParts(
        {
          inlineParts: [{ kind: "file", name: "clip.mp4", uri: "file:///clip.mp4" }],
        },
        known,
      );
      expect(echoed).toBeDefined();
      expect(echoed!.length).toBe(1);
      const first = echoed![0]!;
      expect(first.kind).toBe("file");
      if (first.kind === "file") {
        expect(first.placed).toBe(true);
        expect(first.companionOf).toBe(0);
        expect(first.video).toEqual({
          width: 1280,
          height: 720,
          durationMs: 4000,
          poster: "data:image/jpeg;base64,AAAA",
          frames: [],
        });
      }
    });

    test("canResendAttachments resolves companionOf image blocks via indexed Set", () => {
      expect(
        canResendAttachments({
          inlineParts: [
            { kind: "image", id: "img-1", mimeType: "image/png", blockIndex: 0 },
            { kind: "file", name: "orig.png", companionOf: 0 },
          ],
        }),
      ).toBe(true);
      expect(
        canResendAttachments({
          inlineParts: [
            { kind: "image", id: "img-1", mimeType: "image/png", blockIndex: 0 },
            { kind: "file", name: "orphan.png", companionOf: 99 },
          ],
        }),
      ).toBe(false);
      expect(canResendAttachments({ inlineParts: [{ kind: "pasted", name: "p", text: "" }] })).toBe(false);
      expect(canResendAttachments({ inlineParts: [{ kind: "document", name: "a.pdf" }] })).toBe(false);
    });

    test("restoreInline attaches companion originalPath and skips duplicate legacy images", async () => {
      const row: AcpmuxRow = {
        id: "r1",
        version: 1,
        at: 100,
        kind: "user",
        text: "look",
        inlineParts: [
          { kind: "text", text: "Check " },
          { kind: "image", id: "img-inline", mimeType: "image/png", name: "shot.png", blockIndex: 1 },
          { kind: "file", name: "shot-full.png", uri: "file:///tmp/shot-full.png", companionOf: 1 },
        ],
        images: [
          { id: "img-inline", mimeType: "image/png", name: "shot.png" },
          { id: "img-loose", mimeType: "image/png", name: "loose.png" },
        ],
      };
      const restored = await restoreInline(row, "look", async (id) => ({
        mimeType: "image/png",
        data: id === "img-inline" ? "AAAA" : "BBBB",
      }));
      expect(restored.attachments.length).toBe(2);
      const first = restored.attachments[0]!;
      expect(first.kind).toBe("image");
      if (first.kind === "image") {
        expect(first.originalPath).toBe("/tmp/shot-full.png");
        expect(first.originalName).toBe("shot-full.png");
      }
      expect(restored.attachments[1]!.id).toBe("sent-img-loose");
    });
  });

  describe("OrderedRows", () => {
    const mkRow = (id: string, at: number): AcpmuxRow => ({ id, version: 1, at, kind: "assistant", text: id });

    test("retain compacts ordered array in-place and placeLocalLast handles empty and multiple local rows", () => {
      const rows = new OrderedRows();
      const putEvent = (seq: number, id: string, at: number) => {
        rows.current = seq;
        rows.set(id, mkRow(id, at));
        rows.current = undefined;
      };
      putEvent(1, "a", 10);
      putEvent(2, "b", 20);
      putEvent(3, "c", 30);
      putEvent(4, "d", 40);
      expect(rows.sorted().map((r) => r.id)).toEqual(["a", "b", "c", "d"]);

      // placeLocalLast with 0 local rows keeps existing order cleanly.
      rows.placeLocalLast();
      expect(rows.sorted().map((r) => r.id)).toEqual(["a", "b", "c", "d"]);

      // Add two local rows and placeLocalLast after an event.
      rows.set("loc1", mkRow("loc1", 50));
      rows.set("loc2", mkRow("loc2", 60));
      putEvent(5, "e", 70);
      rows.placeLocalLast();
      expect(rows.sorted().map((r) => r.id)).toEqual(["a", "b", "c", "d", "e", "loc1", "loc2"]);

      // Retain drops middle rows (b, d, loc1) and compacts ordered/orderedIndex cleanly in-place.
      rows.retain((r) => r.id !== "b" && r.id !== "d" && r.id !== "loc1");
      expect(rows.sorted().map((r) => r.id)).toEqual(["a", "c", "e", "loc2"]);
      // Subsequent delete verifies orderedIndex stayed exact after compaction.
      rows.delete("c");
      expect(rows.sorted().map((r) => r.id)).toEqual(["a", "e", "loc2"]);
    });
  });

  describe("outputsSectionModel outputLinks", () => {
    test("strips https://www. prefix and single trailing slash while deduping links", () => {
      const rows: AcpmuxRow[] = [
        {
          id: "m1",
          version: 1,
          at: 1,
          kind: "assistant",
          text: "See https://www.example.com/docs/ and https://www.example.com/docs/ and http://localhost:3000/",
        },
      ];
      expect(outputLinks(rows)).toEqual([
        { url: "https://www.example.com/docs/", label: "example.com/docs" },
        { url: "http://localhost:3000/", label: "localhost:3000" },
      ]);
    });
  });

  describe("looksGallery", () => {
    test("moveOrder swaps adjacent items and rejects edges or missing ids", () => {
      expect(moveOrder(["a", "b", "c"], "b", -1)).toEqual(["b", "a", "c"]);
      expect(moveOrder(["a", "b", "c"], "b", 1)).toEqual(["a", "c", "b"]);
      expect(moveOrder(["a", "b", "c"], "a", -1)).toBeNull();
      expect(moveOrder(["a", "b", "c"], "c", 1)).toBeNull();
      expect(moveOrder(["a", "b", "c"], "z", 1)).toBeNull();
    });

    test("pinnedReference replaces ref suffix with commit sha", () => {
      const card = {
        setup: { id: "ember", name: "Ember", keybindings: 0 },
        source: { reference: "github.com/org/repo/looks/ember@main", commit: "deadbeef12345678" },
      } as unknown as LookConsentCard;
      expect(pinnedReference(card)).toBe("github.com/org/repo/looks/ember@deadbeef12345678");
    });
  });
});
