import { describe, expect, test } from "bun:test";
import { mentionInsert, mentionItems, mentionWantsFiles } from "../src/agent-session/acpmux/mentionItems";
import { parseRecord } from "../src/agent-session/acpmux/annotations/annotationModel";
import { shownCategories } from "../src/pages/settings/categories";
import { RunMessageCache } from "../src/pages/home-channels/runMessages";
import type { HomeRunStep } from "../src/pages/home-channels/types";

describe("wave110 120Hz perf regressions", () => {
  test("mentionItems, mentionWantsFiles, and mentionInsert preserve exact behavior", () => {
    expect(mentionWantsFiles("abc")).toBe(false);
    expect(mentionWantsFiles("abcd")).toBe(true);
    expect(mentionWantsFiles("a.b")).toBe(true);
    expect(mentionWantsFiles("src/")).toBe(true);

    const rows = mentionItems({
      query: "comp",
      files: [{ path: "src/components/Button.tsx" }],
      harnesses: [{ id: "codex", name: "Codex", kind: "codex" } as never],
      extension: [{ app: "gh", prefix: "pr", id: "1", label: "Component PR", insert: "#1 [Component]" } as never],
    });
    expect(rows.some((r) => r.kind === "tool")).toBe(true);
    expect(rows.some((r) => r.kind === "folder" && r.path === "src/components")).toBe(true);
    expect(rows.some((r) => r.kind === "extension")).toBe(true);

    const ext = rows.find((r) => r.kind === "extension")!;
    const inserted = mentionInsert(ext);
    expect(inserted.shown).toBe("#1 [Component] ");
    expect(inserted.markdown).toBe("#1 \\[Component\\] ");
  });

  test("parseRecord parses valid annotations, tracks bytesDropped, and ignores malformed inputs", () => {
    const dropped = new Set<string>();
    const raw = JSON.stringify({
      s1: [
        {
          id: "a1",
          text: "fix typo",
          source: { kind: "message", rowId: "r1", quote: "teh" },
          bytesDropped: true,
        },
        null,
      ],
      empty: [],
    });
    const parsed = parseRecord(raw, dropped);
    expect(parsed.size).toBe(1);
    expect(parsed.get("s1")?.length).toBe(1);
    expect(dropped.has("a1")).toBe(true);
    expect(parseRecord("[]").size).toBe(0);
    expect(parseRecord("not json").size).toBe(0);
  });

  test("shownCategories caches repeated queries by build and cloud visibility", () => {
    const a1 = shownCategories(false, true);
    const a2 = shownCategories(false, true);
    expect(a1).toBe(a2);
    const b1 = shownCategories(true, true);
    expect(b1.length).toBeGreaterThanOrEqual(a1.length);
  });

  test("RunMessageCache reuses cached entries steadily and trims removed steps cleanly", () => {
    const cache = new RunMessageCache();
    const stepA: HomeRunStep = {
      id: "report:1",
      seq: 1,
      at: 0,
      attachments: [],
      links: [],
      kind: "note",
      rev: 1,
      status: "done",
      text: "[Agent] Ready",
    };
    const stepB: HomeRunStep = {
      id: "tool:1",
      seq: 2,
      at: 1,
      attachments: [],
      links: [],
      kind: "tool",
      rev: 1,
      status: "done",
      tool: { name: "read", kind: "read", files: [] },
    };
    const r1 = cache.classify([stepA, stepB], "run-1");
    expect(r1.messages).toHaveLength(1);
    expect(r1.work).toHaveLength(1);

    // Steady-state re-classify hits cache cleanly.
    const r2 = cache.classify([stepA, stepB], "run-1");
    expect(r2.messages[0]!.message).toBe(r1.messages[0]!.message);

    // Duplicate id with removed sibling triggers trim so stale sibling isn't retained.
    const r3 = cache.classify([stepA, stepA], "run-1");
    expect(r3.messages).toHaveLength(2);
    expect(r3.work).toHaveLength(0);

    // Empty steps clears cleanly.
    const r4 = cache.classify([], "run-1");
    expect(r4.messages).toHaveLength(0);
    expect(r4.work).toHaveLength(0);
  });
});
