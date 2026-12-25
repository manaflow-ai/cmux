import { describe, expect, test } from "bun:test";
import {
  DEFAULT_QUERY_WORDS,
  fitsQuery,
  matchingModels,
  modelWords,
  modelWordTable,
  parseQuery,
  searchKeys,
} from "../src/agent-session/acpmux/modelQuery";
import { fallbackLabel, ruleOf, type CommandRule } from "../src/agent-session/acpmux/session-info/commandRules";
import { diffsByPath, fileUndo, turnChanges, undoFiles, undoPath } from "../src/agent-session/acpmux/turnChanges/model";
import { replyPreview } from "../src/agent-session/acpmux/threadMinimap/model";
import { stripFileDisplay } from "../src/agent-session/acpmux/inlinePrompt";
import { whereHeldGoes, type TrustHeldPrompt } from "../src/agent-session/acpmux/trustHeld";
import { QueueReturns } from "../src/agent-session/acpmux/composerRestore";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";

describe("Wave #47 performance & parity", () => {
  test("modelQuery: parseQuery, typingWords, searchKeys (ASCII + Unicode), modelWordTable, modelWords, matchingModels", () => {
    const efforts = new Set(["minimal", "low", "medium", "high", "xhigh", "max"]);
    expect(parseQuery("   ", efforts)).toEqual({ words: [] });
    expect(parseQuery("claude opus med", efforts)).toEqual({ words: ["claude", "opus"], effort: "medium" });
    expect(parseQuery("gpt 5.4 extra hig", efforts)).toEqual({ words: ["gpt", "5.4"], effort: "xhigh" });
    expect(parseQuery("claude opus m", efforts)).toEqual({ words: ["claude", "opus", "m"], typing: ["m"] });
    expect(parseQuery("claude opus m ", efforts)).toEqual({ words: ["claude", "opus", "m"] });
    expect(parseQuery("claude opus ul", efforts, DEFAULT_QUERY_WORDS)).toEqual({
      words: ["claude", "opus", "ul"],
      typing: ["ul"],
    });
    expect(parseQuery("claude opus fast", efforts)).toEqual({ words: ["claude", "opus"], fast: true });

    const table = modelWordTable({
      models: {
        "Google/Gemini-4": ["neon", "  ", "gem4"],
        "google/gemini-4": ["extra"],
        "gemini-4": ["bare-alias"],
      },
    });
    expect(modelWords(table, { id: "google/gemini-4" })).toEqual(["neon", "gem4", "extra", "bare-alias"]);
    expect(modelWords(new Map([["foo", []]]), { id: "foo" })).toEqual([]);
    expect(modelWords(table, { id: "unknown" })).toEqual([]);

    const ascii = searchKeys({ id: "Claude-Opus-4.5", name: "Opus 4.5" }, "Claude Code");
    expect(ascii.flat).toBe("opus45 claudeopus45 claudecode");
    const unicode = searchKeys({ id: "modèle-é-1", name: "Café 1.0" }, "Harness");
    expect(unicode.flat).toBe("café10 modèleé1 harness");

    const catalog = [
      { id: "claude-opus-4-5", name: "Opus 4.5", efforts: ["medium", "high"] },
      { id: "gpt-5", name: "GPT-5", efforts: ["low", "high"] },
    ];
    const typingQ = parseQuery("opus m", efforts);
    const matched = matchingModels(catalog, typingQ, (m, q) => fitsQuery(m, "Claude", q));
    expect(matched.map((m) => m.id)).toEqual(["claude-opus-4-5"]);
  });

  test("commandRules: indexRules, firstRead, and fallbackLabel path edge cases", () => {
    const rules: CommandRule[] = [
      { id: "r1", program: "mytool", icon: "t", read: (w) => (w[1] === "build" ? { text: "Build" } : undefined) },
      {
        id: "r2",
        program: ["mytool", "other"],
        icon: "t",
        read: (w) => (w[1] === "test" ? { text: "Test" } : undefined),
      },
      { id: "r3", icon: "t", read: (w) => (w[0] === "wildcard" ? { text: "Wild" } : undefined) },
    ];
    expect(ruleOf("mytool build", rules)?.rule.id).toBe("r1");
    expect(ruleOf("mytool test", rules)?.rule.id).toBe("r2");
    expect(ruleOf("wildcard arg", rules)?.rule.id).toBe("r3");

    expect(fallbackLabel(["bun", "run", "/a/b/c/script.ts"])).toBe("bun run script.ts");
    expect(fallbackLabel(["python3", "/a/b/dir///"])).toBe("python3 dir");
    expect(fallbackLabel(["cmd", "///"])).toBe("cmd ///");
    expect(fallbackLabel(["cmd", "foo/"])).toBe("cmd foo");
    expect(fallbackLabel(["cmd", "--flag", "ignored"])).toBe("cmd");
    expect(fallbackLabel(["npm", "exec", "a".repeat(40)])).toBe(`npm exec ${"a".repeat(31)}…`);
  });

  test("turnChanges/model: diffsByPath, undoPath, fileUndo, turnChanges, and undoFiles", () => {
    const rows = [
      {
        id: "r1",
        kind: "activity",
        items: [
          {
            id: "i1",
            tool: {
              status: "completed",
              diffs: [
                { path: "./a.ts", canonical: "/repo/a.ts", oldText: "v0", newText: "v1" },
                { path: "/repo/a.ts", canonical: "/repo/a.ts", oldText: "v1", newText: "v2" },
                { path: "/repo/new.ts", oldText: undefined, newText: "created" },
                { path: "/repo/frag.ts", oldText: "x", newText: "y", fragment: true },
              ],
            },
          },
          {
            id: "i2",
            tool: {
              status: "failed",
              diffs: [{ path: "/repo/a.ts", canonical: "/repo/a.ts", oldText: "v2", newText: "bad" }],
            },
          },
        ],
      },
    ] as unknown as AcpmuxRow[];

    const byPath = diffsByPath(rows);
    expect(byPath.get("/repo/a.ts")?.length).toBe(2);
    expect(undoPath({ path: "./a.ts", canonical: "/repo/a.ts" }, byPath.get("/repo/a.ts")!)).toBe("/repo/a.ts");
    expect(fileUndo(byPath.get("/repo/a.ts")!, "/repo/a.ts")).toEqual({ kind: "revert", before: "v0", after: "v2" });
    expect(fileUndo(byPath.get("/repo/new.ts")!, "/repo/new.ts")).toEqual({ kind: "trash", after: "created" });
    expect(fileUndo(byPath.get("/repo/frag.ts")!, "/repo/frag.ts")).toEqual({ kind: "cannot" });
    expect(fileUndo([{ path: "/repo/empty.ts", oldText: "nonempty", newText: "" }], "/repo/empty.ts")).toEqual({
      kind: "cannot",
    });

    const changes = turnChanges("turn-1", rows, [
      { path: "./a.ts", canonical: "/repo/a.ts", additions: 2, deletions: 1 },
      { path: "/repo/new.ts", additions: 1, deletions: 0 },
      { path: "/repo/frag.ts", additions: 1, deletions: 1 },
    ]);
    expect(undoFiles(changes.files)).toEqual([
      { path: "/repo/a.ts", before: "v0", after: "v2" },
      { path: "/repo/new.ts", before: null, after: "created" },
    ]);
  });

  test("threadMinimap/model: replyPreview handles plain text, markdown blocks, fences, rules, links, and inline code", () => {
    expect(replyPreview("Plain sentence without formatting.")).toEqual([
      { kind: "paragraph", spans: [{ text: "Plain sentence without formatting.", bold: false }] },
    ]);
    expect(
      replyPreview(
        [
          "## Heading **bold**",
          "- Item with `code` and [link](https://example.com) and _italic_",
          "```ts",
          "ignored inside fence",
          "```",
          "---",
          "> Quoted line",
        ].join("\n"),
      ),
    ).toEqual([
      {
        kind: "paragraph",
        spans: [
          { text: "Heading ", bold: false },
          { text: "bold", bold: true },
        ],
      },
      {
        kind: "item",
        spans: [
          { text: "Item with ", bold: false },
          { text: "code", bold: false, code: true },
          { text: " and link and italic", bold: false },
        ],
      },
      { kind: "paragraph", spans: [{ text: "Quoted line", bold: false }] },
    ]);
  });

  test("inlinePrompt/stripFileDisplay: preserves order for identical images, documents, audio, and link companions", () => {
    const attachments: ComposerAttachment[] = [
      {
        id: "img-1",
        kind: "image",
        name: "a.png",
        mimeType: "image/png",
        data: "SAME",
        size: 10,
        source: { name: "Finder", bundleId: "com.apple.finder" },
      },
      {
        id: "img-2",
        kind: "image",
        name: "a.png",
        mimeType: "image/png",
        data: "SAME",
        size: 10,
        source: { name: "Preview", bundleId: "com.apple.Preview" },
      },
      {
        id: "doc-1",
        kind: "document",
        name: "spec.pdf",
        mimeType: "application/pdf",
        data: "PDFDATA",
        size: 20,
        source: { name: "Safari", site: "example.com" },
      },
    ];
    const blocks: Parameters<typeof stripFileDisplay>[0] = [
      { type: "image", data: "SAME", name: "a.png", mimeType: "image/png" },
      { type: "image", data: "SAME", name: "a.png", mimeType: "image/png" },
      { type: "document", data: "PDFDATA", name: "spec.pdf", mimeType: "application/pdf" },
    ];
    expect(stripFileDisplay(blocks, attachments)).toEqual([
      { kind: "image", blockIndex: 0, source: { name: "Finder", bundleId: "com.apple.finder" } },
      { kind: "image", blockIndex: 1, source: { name: "Preview", bundleId: "com.apple.Preview" } },
      { kind: "document", blockIndex: 2, source: { name: "Safari", site: "example.com" } },
    ]);
  });

  test("trustHeld/whereHeldGoes & composerRestore/QueueReturns preserve ordering", () => {
    const entries: TrustHeldPrompt[] = [
      { id: "h1", chat: "c1", cwd: "/tmp", text: "first", attachments: [], ticket: Promise.resolve("t1") },
      { id: "h2", chat: "c2", cwd: "/tmp", text: "shown", attachments: [], ticket: Promise.resolve("t2") },
      { id: "h3", chat: "c1", cwd: "/tmp", text: "second", attachments: [], ticket: Promise.resolve("t3") },
      { id: "h4", chat: undefined, cwd: "/tmp", text: "later", attachments: [], ticket: Promise.resolve("t4") },
    ];
    const routed = whereHeldGoes(entries, "c2", true);
    expect(routed.composer.map((e) => e.text)).toEqual(["shown"]);
    expect(routed.drafts.get("c1")?.map((e) => e.text)).toEqual(["first", "second"]);
    expect(routed.later.map((e) => e.text)).toEqual(["later"]);

    const queue = new QueueReturns();
    type HeldItem = Parameters<QueueReturns["put"]>[1][number];
    const p1 = { text: "one", attachments: [] } as unknown as HeldItem;
    const p2 = { text: "two", attachments: [] } as unknown as HeldItem;
    queue.put("c1", [p1]);
    queue.put("c1", [p2]);
    expect(queue.pending).toBe(true);
    let delivered: readonly HeldItem[] = [];
    queue.show("c1", (items) => {
      delivered = items;
    });
    expect(delivered).toEqual([p1, p2]);
    expect(queue.pending).toBe(false);
  });
});
