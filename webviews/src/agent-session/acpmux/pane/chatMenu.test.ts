import { afterEach, describe, expect, test } from "bun:test";
import { setLinkScheme } from "../links";
import type { AcpmuxSnapshot } from "../model";
import { drawnMenuRows } from "../header/chatHeaderToolsModel";
import { nativeChatMenu } from "../header/nativeMenuBindings";
import { chatMenuItems, type ChatMenuDeps } from "./chatMenu";

const t = ((key: string) => key) as ChatMenuDeps["t"];

function buildDeps(overrides: Partial<ChatMenuDeps> = {}): ChatMenuDeps {
  const snapshot = {
    sessionId: "sess-1",
    canFork: true,
    canHandoff: true,
    isWorking: false,
    connection: "connected",
    summary: { sessionId: "sess-1", title: "Fix menu bloat", harness: "claude", family: "claude" },
    rows: [
      { id: "u1", version: 1, at: 1, kind: "user", text: "Trim the chat menu" },
      { id: "a1", version: 1, at: 2, kind: "assistant", text: "Done." },
    ],
  } as unknown as AcpmuxSnapshot;

  return {
    archive: { key: "archive", label: "Archive", icon: "inbox", onSelect: () => {} },
    canContinue: true,
    directClient: { current: { selectedSession: "sess-1" } as ChatMenuDeps["directClient"]["current"] },
    forkable: true,
    handoffLabels: { continueIn: "Hand off to…" } as ChatMenuDeps["handoffLabels"],
    handoffTargets: [{ id: "codex", name: "Codex" } as ChatMenuDeps["handoffTargets"][number]],
    ignoreFailure: () => {},
    lastForkSeq: 2,
    markUnread: { key: "markUnread", label: "Mark as Unread", icon: "envelope", onSelect: () => {} },
    quick: false,
    requestDelete: () => {},
    saveDocumentNatively: async () => "saved",
    setDisplayAnchor: () => {},
    setShareOpen: () => {},
    snapshot,
    t,
    turnActions: { fork: () => {} } as ChatMenuDeps["turnActions"],
    ...overrides,
  };
}

describe("chatMenuItems bloat guardrail", () => {
  afterEach(() => {
    setLinkScheme(undefined);
  });

  test("stays at or below 10 top-level rows with the exact 8 conversation-level actions", () => {
    setLinkScheme("cmux");
    const items = chatMenuItems(buildDeps());
    const rows = drawnMenuRows(items).filter((item) => item !== "separator");

    expect(rows.length).toBeLessThanOrEqual(10);
    expect(rows.map((row) => row.key)).toEqual(["fork", "copy", "transcriptView", "markUnread", "archive", "delete"]);

    const deleteRow = rows.find((row) => row.key === "delete");
    expect(deleteRow?.destructive).toBe(true);

    // Copy submenu keeps link/response/markdown/save and omits Copy Session ID (which stays in ⌘K).
    const copy = rows.find((row) => row.key === "copy");
    expect(copy?.children?.map((child) => child.key)).toEqual([
      "copyLink",
      "copyResponse",
      "copyMarkdown",
      "saveMarkdown",
    ]);

    // Transcript view submenu keeps Messages/Normal/Thinking/Verbose, Wrap lines, and Text & Width.
    const view = rows.find((row) => row.key === "transcriptView");
    expect(view?.children?.map((child) => child.key)).toEqual(
      expect.arrayContaining([
        "detail.messages",
        "detail.normal",
        "detail.thinking",
        "detail.verbose",
        "transcriptView.wrap",
        "display",
      ]),
    );
  });

  test("excludes tab chrome, header duplicates, machine lifecycle, and developer/debug bloat", () => {
    const items = chatMenuItems(buildDeps());
    const keys = items.filter((item) => item !== "separator").map((row) => row.key);

    for (const forbidden of [
      "switchToTerminal",
      "moveToTerminal",
      "rename",
      "pin",
      "moveRight",
      "newWorkspace",
      "newWindow",
      "floatingChat",
      "close",
      "sideChat",
      "newTerminal",
      "newBrowser",
      "forkTo",
      "sendPromptAgain",
      "moveMachine",
      "pauseMachine",
      "resumeMachine",
      "deleteMachine",
      "instructions",
      "projectFiles",
      "inspector",
      "replay",
      "steerQueue",
      "backgroundTasks",
      "checkpoint",
      "revokeAccess",
      "setAvatar",
      "removeAvatar",
    ]) {
      expect(keys).not.toContain(forbidden);
    }
  });
});

const keysOf = (items: ReturnType<typeof chatMenuItems>) =>
  drawnMenuRows(items).map((row) => (row === "separator" ? "-" : row.key));

describe("one chat menu for every agent", () => {
  const snapshotWith = (deps: ChatMenuDeps, patch: Record<string, unknown>) =>
    ({ ...deps.snapshot, ...patch }) as unknown as AcpmuxSnapshot;

  test("Claude, Codex, Antigravity and opencode chats draw the same rows in the same order", () => {
    setLinkScheme("cmux");
    const base = buildDeps();
    const keys = ["claude", "codex", "antigravity", "gemini", "opencode"].map((harness) =>
      keysOf(
        chatMenuItems({
          ...base,
          snapshot: snapshotWith(base, {
            summary: { sessionId: "sess-1", title: "t", harness, family: harness },
          }),
        }),
      ),
    );
    for (const each of keys) expect(each).toEqual(keys[0]!);
    setLinkScheme(undefined);
  });

  test("Hand off to… is never drawn; a bare /continue still opens on its agents", () => {
    const items = chatMenuItems(buildDeps());
    expect(keysOf(items)).not.toContain("continue");
    const handoff = items.find((row) => row !== "separator" && row.key === "continue");
    expect(handoff !== "separator" && handoff?.expandOnly).toBe(true);
    expect(handoff !== "separator" && handoff?.children?.map((child) => child.key)).toEqual(["codex"]);
    // It sits after every group, so the drawn menu never ends on a line.
    expect(drawnMenuRows(items).at(-1)).not.toBe("separator");
  });

  test("the native menu gets Hand off to… hidden, so /continue's openMenu still finds its agents", () => {
    const calls: string[] = [];
    const scope = globalThis as { window?: unknown };
    const hadWindow = "window" in scope;
    const savedWindow = scope.window;
    const record = (method: string) => (params: Record<string, unknown>) => {
      calls.push(`${method}:${String(params.harness)}`);
      return Promise.resolve(undefined);
    };
    scope.window = {
      cmuxAcpmuxActions: {
        "chat.switchModel": record("chat.switchModel"),
        "chat.handoff.prepare": record("chat.handoff.prepare"),
      },
    };
    try {
      const binding = nativeChatMenu(chatMenuItems(buildDeps()));
      const handoff = binding?.items.find((item) => item.id === "continue");
      expect(handoff?.hidden).toBe(true);
      expect(handoff?.children?.map((child) => child.id)).toEqual(["continue/codex"]);
      expect(binding?.items.filter((item) => !item.hidden).map((item) => item.id)).not.toContain("continue");
      binding?.invoke("continue/codex");
      expect(calls).toEqual(["chat.switchModel:codex"]);
    } finally {
      if (hadWindow) scope.window = savedWindow;
      else delete scope.window;
    }
  });

  test("a turn running or nothing answered yet disables Fork and Copy rows instead of dropping them", () => {
    const base = buildDeps();
    const fresh = chatMenuItems({
      ...base,
      lastForkSeq: undefined,
      snapshot: snapshotWith(base, { rows: [{ id: "u1", version: 1, at: 1, kind: "user", text: "hi" }] }),
    });
    expect(keysOf(fresh)).toEqual(keysOf(chatMenuItems(base)));
    const fork = fresh.find((row) => row !== "separator" && row.key === "fork");
    expect(fork !== "separator" && fork?.disabled).toBe(true);
    const working = chatMenuItems({
      ...base,
      snapshot: snapshotWith(base, {
        isWorking: true,
        summary: { sessionId: "sess-1", title: "t", harness: "antigravity", family: "antigravity" },
      }),
    });
    expect(keysOf(working)).toEqual(keysOf(chatMenuItems(base)));
  });

  test("Fork is left out only where acpmux serves no forks for the chat", () => {
    const base = buildDeps();
    const items = chatMenuItems({ ...base, snapshot: snapshotWith(base, { canFork: false }) });
    expect(keysOf(items)).not.toContain("fork");
    expect(keysOf(items)[0]).toBe("copy");
  });
});
