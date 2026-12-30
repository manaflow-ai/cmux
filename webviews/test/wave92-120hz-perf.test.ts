import { describe, expect, test } from "bun:test";
import { moreLabel, needsYou, type CapChat, type CapProject } from "../src/sidebar/projectCapsModel";
import { diffChangeSpriteSheet, diffStatSpriteSheet } from "../src/file-tree-stats";
import { scanReferences } from "../src/githubRefsStore";

describe("Wave 92 — sidebar/projectCapsModel single-pass needsYou & moreLabel", () => {
  test("orders waiting before unread across projects and caps shown at 3", () => {
    const mk = (id: string, state: CapChat["state"]): CapChat =>
      ({ id, title: id, state, age: "1m" }) as unknown as CapChat;
    const projects: CapProject[] = [
      {
        id: "p1",
        name: "P1",
        chats: [mk("u1", "unread"), mk("w1", "waiting"), mk("idle", "idle")],
      } as unknown as CapProject,
      {
        id: "p2",
        name: "P2",
        chats: [mk("w2", "waiting"), mk("u2", "unread"), mk("w3", "waiting")],
      } as unknown as CapProject,
    ];
    const result = needsYou(projects);
    expect(result.shown.map((c) => c.id)).toEqual(["w1", "w2", "w3"]);
    expect(result.rest.map((c) => c.id)).toEqual(["u1", "u2"]);
    expect(result.more).toBe(2);
  });

  test("moreLabel sums remaining pageCounts without slicing", () => {
    const layout = { rows: [], pages: 3, pageCounts: [5, 4, 3] };
    expect(moreLabel(layout, 1)).toEqual({ kind: "more", count: 7 });
    expect(moreLabel(layout, 3)).toEqual({ kind: "less" });
  });
});

describe("Wave 92 — file-tree-stats direct symbol concatenation & githubRefsStore WASM decode", () => {
  test("diffStatSpriteSheet and diffChangeSpriteSheet emit valid SVG symbols without Array.from", () => {
    const measure = (s: string) => s.length * 7;
    const sprite = diffStatSpriteSheet(
      [
        { added: 3, deleted: 1 },
        { added: 0, deleted: 2 },
      ],
      measure,
    );
    expect(sprite.startsWith("<svg ")).toBe(true);
    expect(sprite.includes("<symbol ")).toBe(true);
    expect(sprite.endsWith("</svg>")).toBe(true);

    const changeSprite = diffChangeSpriteSheet(
      [
        { change: "modified", stats: { added: 3, deleted: 1 } },
        { change: "deleted", stats: { added: 0, deleted: 2 } },
      ],
      measure,
    );
    expect(changeSprite.startsWith("<svg ")).toBe(true);
    expect(changeSprite.includes("<symbol ")).toBe(true);
    expect(changeSprite.endsWith("</svg>")).toBe(true);
  });

  test("githubRefsStore decodes embedded WASM binary and scans known references", () => {
    const refs = scanReferences("See cmux#12345 for details");
    expect(Array.isArray(refs)).toBe(true);
    expect(refs.some((ref) => ref.number === 12345)).toBe(true);
  });
});
