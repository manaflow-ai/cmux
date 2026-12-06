import { afterEach, describe, expect, test } from "bun:test";
import { setLinkScheme } from "../links";
import type { AcpmuxSnapshot } from "../model";
import { chatMenuHasRows, chatMenuItems, type ChatMenuDeps } from "./chatMenu";

const scope = globalThis as Record<string, unknown>;
const hadWindow = "window" in scope;
const savedWindow = scope.window;

afterEach(() => {
  setLinkScheme(undefined);
  if (hadWindow) scope.window = savedWindow;
  else delete scope.window;
});

function makeDeps(overrides: Partial<ChatMenuDeps> = {}): ChatMenuDeps {
  const snapshot = {
    sessionId: "sess-1",
    canHandoff: true,
    isWorking: false,
    connection: "connected",
    summary: { sessionId: "sess-1", title: "Menu audit" },
    rows: [
      { id: "u1", version: 1, at: 1, kind: "user", text: "Trim the menu" },
      { id: "a1", version: 1, at: 2, kind: "assistant", text: "Done." },
    ],
  } as unknown as AcpmuxSnapshot;
  return {
    archive: { key: "archive", label: "Archive", icon: "inbox", onSelect: () => {} },
    canContinue: true,
    directClient: { current: { selectedSession: "sess-1" } as ChatMenuDeps["directClient"]["current"] },
    forkable: true,
    handoffLabels: { continueIn: "Hand off to…" } as ChatMenuDeps["handoffLabels"],
    handoffTargets: [{ id: "codex", name: "Codex" }],
    ignoreFailure: () => {},
    lastForkSeq: 7,
    markUnread: { key: "markUnread", label: "Mark as Unread", icon: "unread.dot", onSelect: () => {} },
    quick: false,
    requestDelete: () => {},
    saveDocumentNatively: async () => "saved",
    setDisplayAnchor: () => {},
    setShareOpen: () => {},
    snapshot,
    t: ((key: string) => key) as ChatMenuDeps["t"],
    turnActions: { fork: () => {} } as unknown as ChatMenuDeps["turnActions"],
    ...overrides,
  };
}

describe("chatMenuItems (Wave 0 Cut 3)", () => {
  test("renders only the 8 conversation-level rows in 3 groups", () => {
    setLinkScheme("cmux");
    scope.window = { webkit: { messageHandlers: { agentSession: { postMessage: () => {} } } } };
    const items = chatMenuItems(makeDeps());
    const shape = items.map((item) => (item === "separator" ? "---" : item.key));
    expect(shape).toEqual([
      "fork",
      "continue",
      "---",
      "share",
      "copy",
      "transcriptView",
      "---",
      "markUnread",
      "archive",
      "delete",
    ]);
    const copy = items.find((item) => item !== "separator" && item.key === "copy");
    expect(copy && copy !== "separator" ? copy.children?.map((child) => child.key) : []).toEqual([
      "copyLink",
      "copyResponse",
      "copyMarkdown",
      "saveMarkdown",
    ]);
    const del = items.find((item) => item !== "separator" && item.key === "delete");
    expect(del && del !== "separator" ? del.destructive : false).toBe(true);
  });

  test("Quick Chat keeps only chat actions without tab-only items", () => {
    const items = chatMenuItems(makeDeps({ quick: true }));
    const shape = items.map((item) => (item === "separator" ? "---" : item.key));
    expect(shape).toEqual(["fork", "continue", "---", "copy", "transcriptView", "---", "delete"]);
    expect(chatMenuHasRows(true, undefined)).toBe(false);
    expect(chatMenuHasRows(true, "sess-1")).toBe(true);
    expect(chatMenuHasRows(false, undefined)).toBe(true);
  });
});
