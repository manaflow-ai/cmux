import { describe, expect, it } from "bun:test";
import {
  framesNote,
  framesNoteVideo,
  frameTextOf,
  isFramesNote,
  isVideoFrameName,
  videoFromFrames,
  withoutVideoFrames,
} from "../src/agent-session/acpmux/composer/videoPrompt";
import { foldMessageRuns } from "../src/agent-session/acpmux/conversation/messageRuns";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import {
  groupByRepo,
  guessProjectRepo,
  inPlaces,
  isHomeFolder,
  isScratchFolder,
  shownRepoRows,
} from "../src/agent-session/acpmux/projectRepos";
import {
  openParens,
  plainChange,
  readableChange,
  shortTitle,
  withoutWorkCodes,
} from "../src/pages/changelog/readableChange";
import { parseRoute, routeHash } from "../src/pages/home-channels/routes";
import {
  categories,
  categoryById,
  categoryRows,
  isCard,
  isCategory,
  shownSidebarSections,
} from "../src/pages/settings/categories";

describe("TS/Web Wave #63 parity & edge cases", () => {
  describe("acpmux/projectRepos: hoisted worktree patterns, single-pass groupByRepo & shownRepoRows", () => {
    it("preserves exact pattern precedence for overlapping worktree path shapes", () => {
      expect(guessProjectRepo("/conductor/workspaces/foo-worktrees/bar")).toEqual({
        root: "\u0000repo:foo-worktrees",
        name: "foo-worktrees",
        branch: "bar",
      });
      expect(guessProjectRepo("/checkouts/foo-worktrees/feat--1")).toEqual({
        root: "\u0000repo:foo-worktrees",
        name: "foo-worktrees",
        branch: "feat/1",
      });
      expect(guessProjectRepo("/Users/dev/.cmux/worktrees.noindex/cmux/lane-1/")).toEqual({
        root: "\u0000repo:cmux",
        name: "cmux",
        branch: "lane-1",
      });
      expect(guessProjectRepo("/Users/dev/wt/lanes/lane-2/cmux")).toEqual({
        root: "\u0000repo:cmux",
        name: "cmux",
        branch: "lane-2",
      });
      expect(isHomeFolder("/Users/dev///")).toBe(true);
      expect(isScratchFolder("/private/tmp/work")).toBe(true);
    });

    it("groups folders by repo, orders with inPlaces, and filters worktrees cleanly in shownRepoRows", () => {
      const mainRepo = { root: "/Users/dev/Projects/cmux", name: "cmux", github: "manaflow-ai/cmux" };
      const folders = [
        { id: "/Users/dev/Projects/cmux", label: "cmux", repo: mainRepo },
        { id: "/Users/dev/.cmux/worktrees/cmux/feat-search", label: "feat-search" },
        { id: "/Users/dev", label: "dev" },
        { id: "/tmp/scratch", label: "scratch" },
      ];
      const groups = groupByRepo(folders);
      expect(groups).toHaveLength(1);
      expect(groups[0]!.members).toHaveLength(2);
      expect(shownRepoRows(groups, "cmux", new Set())[0]?.worktrees).toEqual([]);
      expect(shownRepoRows(groups, "cmux feat-search", new Set())[0]?.worktrees.map((w) => w.id)).toEqual([
        "/Users/dev/.cmux/worktrees/cmux/feat-search",
      ]);
      expect(inPlaces([{ cwd: "/b" }, { cwd: "/a" }], ["/a", "/b"]).map((x) => x.cwd)).toEqual(["/a", "/b"]);
    });
  });

  describe("pages/changelog/readableChange: guarded work codes, single-pass plainChange & O(N) shortTitle", () => {
    it("strips work codes after conventional prefixes, handles VoiceOver, and cuts clauses outside parens", () => {
      expect(withoutWorkCodes("P0 RESIZE KEYS K4: Keep tab bar steady")).toBe("Keep tab bar steady");
      expect(readableChange("fix: P0 RESIZE KEYS K4: keep tab bar steady").title).toBe("Keep tab bar steady");
      expect(plainChange("Redesign Cloud connection gates with human targets", undefined, "en-US")).toEqual({
        title: "Cloud connects with clearer status",
      });
      expect(plainChange("Show VoiceOver announcements for active tabs", undefined, "en-US")?.title).toBe(
        "Show VoiceOver announcements for active tabs",
      );
      expect(openParens("a (b (c) d")).toBe(1);
      expect(shortTitle("Keep tabs (left, right, and center) visible, so switching never jumps", 55)).toBe(
        "Keep tabs (left, right, and center) visible",
      );
    });
  });

  describe("composer/videoPrompt: O(1) non-video withoutVideoFrames & zero-split timeMs", () => {
    it("returns non-video rows untouched without splitting text and still strips video frames accurately", () => {
      const plain = { text: "hello\nworld", images: [{ id: "img1", mimeType: "image/png", name: "screen.png" }] };
      expect(withoutVideoFrames(plain)).toBe(plain);

      const note = framesNote("demo.mp4", 16_000, 1280, 720, [0, 8_000]);
      expect(isFramesNote(note)).toBe(true);
      expect(framesNoteVideo(note)).toEqual({ name: "demo.mp4", durationMs: 16_000, frames: 2 });
      expect(isVideoFrameName("demo.mp4 frame at 0:00.0")).toBe(true);
      expect(isVideoFrameName("DEMO.MP4 FRAME AT 1:02:03.4")).toBe(true);
      expect(isVideoFrameName("short.png")).toBe(false);

      const info = videoFromFrames(note, [{ name: "demo.mp4 frame at 0:08.0", data: "abc", scene: true }]);
      expect(info?.frames).toEqual([{ atMs: 8_000, data: "abc", scene: true }]);

      const isFrame = frameTextOf(["demo.mp4 frame at 0:00.0"]);
      expect(isFrame(note)).toBe(true);
      expect(isFrame("demo.mp4 frame at 0:00.0 (new scene)")).toBe(true);

      const stripped = withoutVideoFrames({
        text: `Watch\n${note}\ndemo.mp4 frame at 0:00.0`,
        images: [{ id: "img2", mimeType: "image/jpeg", name: "demo.mp4 frame at 0:00.0" }],
      });
      expect(stripped.text).toBe("Watch");
      expect(stripped.images).toEqual([]);
    });
  });

  describe("conversation/messageRuns: O(N) compaction-between-activities & single-pass foldedRun", () => {
    it("folds activity runs split by a compaction and ignores edge compactions", () => {
      const act = (id: string, v: number): AcpmuxRow => ({
        id,
        version: v,
        at: v * 10,
        kind: "activity",
        foldRun: true,
        items: [
          { kind: "tool", text: "read", tool: { id: `t_${id}`, title: "Read", kind: "read", status: "completed" } },
        ],
      });
      const comp = (id: string, v: number): AcpmuxRow => ({
        id,
        version: v,
        at: v * 10,
        kind: "compaction",
        compaction: { state: "completed" },
      });
      const emptyFolds = { has: () => false } as unknown as Parameters<typeof foldMessageRuns>[1];

      const folded = foldMessageRuns([act("a1:fold", 1), comp("c1", 2), act("a2", 3)], emptyFolds, false);
      expect(folded).toHaveLength(1);
      expect(folded[0]?.kind).toBe("messageRun");
      expect(folded[0]?.messageRun?.rows).toEqual(["a1:fold", "a1", "c1", "a2"]);

      // Compaction only at edge (not between two activity runs) does not fold without messages
      const edgeOnly = foldMessageRuns([comp("c0", 1), act("a1", 2)], emptyFolds, false);
      expect(edgeOnly).toHaveLength(2);
    });
  });

  describe("pages/settings/categories: O(1) Set/Map lookups & fresh categoryRows copy", () => {
    it("resolves cards, categories, rows, and sidebar sections identically", () => {
      expect(isCard("themeStudio")).toBe(true);
      expect(isCard("notACard")).toBe(false);
      const firstId = categories[0]!.id;
      expect(isCategory(firstId)).toBe(true);
      expect(isCategory("nonexistent")).toBe(false);
      expect(categoryById(firstId)).toBe(categories[0]);
      expect(categoryById("nonexistent")).toBe(categories[0]);

      const rows1 = categoryRows(firstId);
      const rows2 = categoryRows(firstId);
      expect(rows1).toEqual(rows2);
      expect(rows1).not.toBe(rows2);
      expect(shownSidebarSections(true).length).toBeGreaterThan(0);
    });
  });

  describe("pages/home-channels/routes: zero-regex parseRoute parity", () => {
    it("round-trips every route with optional trailing slash and rejects malformed ids/extra slashes", () => {
      const routes = [
        { kind: "newMessage" as const },
        { kind: "newChief" as const },
        { kind: "invite" as const, conversation: "conv_1-A" },
        { kind: "editChief" as const, chief: "chief-9" },
        { kind: "archiveChief" as const, chief: "chief_2" },
      ];
      for (const route of routes) {
        const hash = routeHash(route);
        expect(parseRoute(hash)).toEqual(route);
        expect(parseRoute(`${hash}/`)).toEqual(route);
        expect(parseRoute(`${hash}//`)).toBeUndefined();
      }
      expect(parseRoute("#/conversation//invite")).toBeUndefined();
      expect(parseRoute("#/chief/a.b/edit")).toBeUndefined();
      expect(parseRoute("#/conversation/c1/message/m1")).toBeUndefined();
    });
  });
});
