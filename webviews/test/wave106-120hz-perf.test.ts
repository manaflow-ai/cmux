import { describe, expect, test } from "bun:test";
import { CloudHome } from "../src/pages/home-channels/cloudHome";
import { gestureFields } from "../src/pages/home-channels/chiefEditing";
import {
  PHASE1_CONDITIONAL,
  PHASE1_PAGES,
  PHASE1_SUMMARIES,
  PHASE1_TITLES,
  phase1CustomRowSection,
} from "../src/pages/settings/phase1Overhaul";
import { toJSON, uniqueID } from "../src/pages/settings/density";

describe("wave106 120Hz perf optimizations", () => {
  describe("CloudHome.localize zero-alloc walk", () => {
    test("rewrites participant IDs in user fields, authors, participants, and read_cursors", () => {
      const cloud = Object.create(CloudHome.prototype) as CloudHome;
      (cloud as unknown as { participant?: string }).participant = "u-me";

      const payload = {
        author: "u-me",
        dm_peer: "u-other",
        authors: ["u-me", "u-other"],
        read_cursors: { "u-me": 12, "u-other": 9 } as Record<string, number>,
        participants: [
          { id: "u-me", name: "Me" },
          { id: "u-other", name: "Other" },
        ],
        nested: {
          mention: "u-me",
          id: "u-me", // outside participants array, should NOT be swapped
        },
      };

      const localized = cloud.localize(payload);
      expect(localized.author).toBe("user_local");
      expect(localized.dm_peer).toBe("u-other");
      expect(localized.authors).toEqual(["user_local", "u-other"]);
      expect(localized.read_cursors).toEqual({ user_local: 12, "u-other": 9 });
      expect(localized.participants).toEqual([
        { id: "user_local", name: "Me" },
        { id: "u-other", name: "Other" },
      ]);
      expect(localized.nested).toEqual({ mention: "user_local", id: "u-me" });
    });
  });

  describe("chiefEditing.gestureFields", () => {
    test("copies engine entries via Object.hasOwn and preserves empty string fallback", () => {
      const fields = gestureFields(undefined, {
        profile: { name: "Chief", role: "Lead", personality: "calm", instructions: "help" },
        engine: { harness: "claude", model: "", effort: "high" },
        picture: undefined,
      });
      expect(fields.harness).toBe("claude");
      expect(fields.model).toBe("");
      expect(fields.effort).toBe("high");
      expect(fields.personality).toBe("calm");
    });
  });

  describe("settings phase1Overhaul single-pass maps", () => {
    test("builds customRowSections, pages, titles, summaries, and conditionals consistently", () => {
      expect(phase1CustomRowSection("general.storage")).toBeTruthy();
      expect(phase1CustomRowSection("nonexistent.key")).toBeNull();
      expect(Object.keys(PHASE1_PAGES).length).toBeGreaterThan(0);
      expect(Object.keys(PHASE1_TITLES).length).toBeGreaterThan(0);
      expect(PHASE1_SUMMARIES["home.chiefBubbleStyle"]).toContain("Chief");
      expect(typeof PHASE1_CONDITIONAL).toBe("object");
    });
  });

  describe("settings density toJSON and uniqueID", () => {
    test("omits empty tokens map without Object.keys and preserves non-empty tokens", () => {
      const withoutTokens = toJSON({ id: "c1", name: "Custom", level: 0, tokens: {} });
      expect("tokens" in withoutTokens).toBe(false);

      const withTokens = toJSON({ id: "c2", name: "Custom 2", level: 0, tokens: { gap: 8 } });
      expect(withTokens.tokens).toEqual({ gap: 8 });

      expect(uniqueID("Compact", [])).not.toBe("compact");
      expect(uniqueID("My Studio", [{ id: "my-studio", name: "My Studio", level: 0 }])).toBe("my-studio-2");
    });
  });
});
