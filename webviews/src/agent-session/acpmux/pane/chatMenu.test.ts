import { afterEach, describe, expect, test } from "bun:test";
import { setLinkScheme } from "../links";
import { createStopWaiter } from "../cloudMachineMenu";
import { routeCloudMachines } from "../cloudMachines";
import type { AcpmuxSnapshot } from "../model";
import { chatMenuItems, type ChatMenuDeps } from "./chatMenu";

const t = ((key: string) => key) as ChatMenuDeps["t"];

function buildDeps(overrides: Partial<ChatMenuDeps> = {}): ChatMenuDeps {
  const snapshot = {
    sessionId: "sess-1",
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
    const rows = items.filter((item) => item !== "separator");

    expect(rows.length).toBeLessThanOrEqual(10);
    expect(rows.map((row) => row.key)).toEqual([
      "fork",
      "continue",
      "copy",
      "transcriptView",
      "markUnread",
      "archive",
      "delete",
    ]);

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

  test("a Cloud chat gets one Cloud machine row; Pause and Delete are in it, and a refusal is said", async () => {
    const said: string[] = [];
    const asked: string[] = [];
    routeCloudMachines(async (method) => {
      asked.push(method);
      if (method === "cloudMachine.pause") throw new Error("refused");
      return { machines: [] };
    });
    const client = {
      selectedSession: "sess-1",
      shownSession: () => ({ sessionId: "sess-1" }),
      turnRunning: () => false,
    };
    const items = chatMenuItems(
      buildDeps({
        chatMachine: { id: "m_1", name: "dev", stage: "ready" } as ChatMenuDeps["chatMachine"],
        directClient: { current: client as unknown as ChatMenuDeps["directClient"]["current"] },
        notices: { transient: (text) => said.push(text) },
        stopWaiter: createStopWaiter(),
      }),
    );
    const rows = items.filter((item) => item !== "separator");
    expect(rows.length).toBeLessThanOrEqual(10);
    const children = rows.find((row) => row.key === "cloudMachine")?.children ?? [];
    expect(children.map((child) => child.key)).toEqual(["pauseMachine", "deleteMachine"]);
    children[0]!.onSelect();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(asked[0]).toBe("cloudMachine.pause");
    expect(said).toEqual(["chatMenu.machinePauseFailed"]);
    routeCloudMachines(undefined);
  });

  test("opening the menu of a chat on a paused machine asks nothing of the machine", async () => {
    const asked: string[] = [];
    routeCloudMachines(async (method) => {
      asked.push(method);
      return { machines: [] };
    });
    const items = chatMenuItems(
      buildDeps({
        chatMachine: { id: "m_2", name: "dev", stage: "paused" } as ChatMenuDeps["chatMachine"],
        stopWaiter: createStopWaiter(),
      }),
    );
    const machine = items.find((item) => item !== "separator" && item.key === "cloudMachine");
    const children = (machine && machine !== "separator" && machine.children) || [];
    expect(children.map((child) => [child.key, Boolean(child.note)])).toEqual([
      ["machinePaused", true],
      ["resumeMachine", false],
      ["deleteMachine", false],
    ]);
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(asked).toEqual([]);
    routeCloudMachines(undefined);
  });
});
