import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { conversationMarkdown, copyRow } from "./copyRow";

describe("conversationMarkdown", () => {
  test("uses role headings and folds tool calls to short lines", () => {
    const rows: AcpmuxRow[] = [
      { id: "u", version: 1, at: 1, kind: "user", text: "Please inspect the file" },
      {
        id: "a",
        version: 1,
        at: 2,
        kind: "assistant",
        text: "I will inspect it.",
        items: [
          {
            kind: "tool",
            text: "Read package.json",
            tool: { id: "t", title: "Read package.json", kind: "read", status: "completed", output: "secret" },
          },
        ],
      },
    ];

    expect(conversationMarkdown(rows)).toBe(
      "**User:**\nPlease inspect the file\n\n**Assistant:**\nI will inspect it.\n\n- Tool: Read package.json",
    );
  });

  test("bounds folded tool titles and never copies tool output", () => {
    const title = "Read " + "a".repeat(300);
    const rows: AcpmuxRow[] = [
      {
        id: "a",
        version: 1,
        at: 1,
        kind: "assistant",
        items: [{ kind: "tool", text: title, tool: { id: "t", title, status: "completed", output: "secret output" } }],
      },
    ];
    const copied = conversationMarkdown(rows);
    expect(copied.length).toBeLessThan(180);
    expect(copied).not.toContain("secret output");
    expect(copied.endsWith("…")).toBe(true);
  });

  test("skips hidden blank bookkeeping and only labels an empty prompt with images", () => {
    const rows: AcpmuxRow[] = [
      { id: "hidden", version: 1, at: 1, kind: "user", text: "", incoming: { kind: "hidden" } },
      { id: "blank", version: 1, at: 2, kind: "user", text: "" },
      { id: "image", version: 1, at: 3, kind: "user", text: "", images: [{ id: "i", mimeType: "image/png" }] },
    ];
    expect(conversationMarkdown(rows)).toBe("**User:**\n(attachment)");
  });

  test("header Markdown selection can use the complete-history bridge", async () => {
    let copied = "";
    const menu = copyRow(
      {
        link: undefined,
        sessionId: "chat-1",
        rows: [
          { id: "u", version: 1, at: 1, kind: "user", text: "loaded" },
          { id: "a", version: 1, at: 2, kind: "assistant", text: "answer" },
        ],
      },
      (text) => {
        copied = text;
      },
      undefined,
      async () => "**User:**\nolder and loaded",
    );
    const markdown = menu?.children?.find((child) => child.key === "copyMarkdown");
    markdown?.onSelect?.();
    await Promise.resolve();
    await Promise.resolve();
    expect(copied).toBe("**User:**\nolder and loaded");
  });
  test("Save as Markdown shows once a reply exists and a host saves", () => {
    const rows: AcpmuxRow[] = [
      { id: "u", version: 1, at: 1, kind: "user", text: "q" },
      { id: "a", version: 1, at: 2, kind: "assistant", text: "answer" },
    ];
    let saved = 0;
    const keys = (items: ReturnType<typeof copyRow>) => items?.children?.map((child) => child.key) ?? [];
    const withSave = copyRow(
      { link: undefined, sessionId: "chat-1", rows },
      () => {},
      undefined,
      undefined,
      () => {
        saved++;
      },
    );
    expect(keys(withSave)).toEqual(["copyResponse", "copyMarkdown", "saveMarkdown"]);
    withSave?.children?.find((child) => child.key === "saveMarkdown")?.onSelect?.();
    expect(saved).toBe(1);
    // No host save: no row.
    expect(keys(copyRow({ link: undefined, sessionId: "chat-1", rows }, () => {}))).not.toContain("saveMarkdown");
    // Nothing answered yet: the same rows, disabled (one menu shape for every chat, pane/chatMenu.ts).
    const unanswered = copyRow(
      { link: undefined, sessionId: "chat-1", rows: rows.slice(0, 1) },
      () => {},
      undefined,
      undefined,
      () => {},
    );
    expect(keys(unanswered)).toEqual(["copyResponse", "copyMarkdown", "saveMarkdown"]);
    expect(unanswered?.children?.every((child) => child.disabled)).toBe(true);
  });
});
