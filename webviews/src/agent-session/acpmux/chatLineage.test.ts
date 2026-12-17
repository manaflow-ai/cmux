import { describe, expect, test } from "bun:test";
import { ChatLineage, chatKeyFor, continuesChat } from "./chatLineage";
import { HarnessSwitch, applySwitch, type SwitchPort } from "./harnessSwitch";
import type { AcpmuxSnapshot } from "./model";

// Leo, 2026-12-08: "are there other casees where it'd reload the chat? we basically never want that".
describe("chat lineage", () => {
  test("does not suppress a New Tab for a stale key without a session", () => {
    expect(continuesChat({ chatKey: "old-chat", sessionId: undefined, switching: undefined })).toBe(false);
    expect(
      continuesChat({
        chatKey: "old-chat",
        sessionId: undefined,
        switching: { harness: "codex", name: "Codex", phase: "starting" },
      }),
    ).toBe(true);
    expect(continuesChat({ chatKey: "old-chat", sessionId: "new-session", switching: undefined })).toBe(true);
  });

  test("a switch's new session keeps the chat it began from, through every hop", () => {
    const lineage = new ChatLineage();
    expect(lineage.of("a")).toBe("a");
    expect(lineage.link("a", "b")).toBe(true);
    expect(lineage.link("b", "c")).toBe(true);
    expect([lineage.of("a"), lineage.of("b"), lineage.of("c")]).toEqual(["a", "a", "a"]);
    // Back to the empty chat the switch left: already this chat, nothing to link.
    expect(lineage.link("c", "a")).toBe(false);
    expect(lineage.of("a")).toBe("a");
    // Another chat opened in the pane is its own.
    expect(lineage.of("z")).toBe("z");
  });

  test("while the switch starts its session the key is the chat it began from", () => {
    const lineage = new ChatLineage();
    const intent = { shown: true, from: "a" };
    expect(chatKeyFor(lineage, undefined, intent)).toBe("a");
    lineage.link("a", "b");
    expect(chatKeyFor(lineage, "b", { ...intent, sessionId: "b" })).toBe("a");
    expect(chatKeyFor(lineage, "b", undefined)).toBe("a");
    // A switch held for the next send (not shown) keys the chat on screen.
    expect(chatKeyFor(lineage, "a", { shown: false, from: "a" })).toBe("a");
  });
});

function snapshot(sessionId: string | undefined, harness = "claude"): AcpmuxSnapshot {
  return {
    rows: [],
    catalog: [
      { id: "claude", name: "Claude Code", models: [] },
      { id: "codex", name: "Codex", models: [] },
    ],
    sessions: [],
    queue: [],
    isWorking: false,
    ...(sessionId ? { sessionId, summary: { sessionId, harness, turnCount: 0 } } : {}),
  } as unknown as AcpmuxSnapshot;
}

describe("a harness or account switch in an empty chat", () => {
  test("keeps one chat key from the pick to the new session on screen", async () => {
    let shown: string | undefined = "a";
    let started = 0;
    const opened: string[] = [];
    const port: SwitchPort = {
      turnRunning: () => false,
      shown: () => (shown ? { sessionId: shown, harness: "claude", empty: true } : undefined),
      create: async () => `s${++started}`,
      leave: () => {
        shown = undefined;
      },
      open: async (sessionId) => {
        opened.push(sessionId);
        shown = sessionId;
        return sessionId;
      },
      attached: async () => true,
      send: async () => undefined,
      setModel: async () => undefined,
      setMode: async () => undefined,
      setConfig: async () => undefined,
      discard: () => undefined,
      prewarm: () => undefined,
      prewarmSupported: () => false,
    };
    const store = new HarnessSwitch({ now: () => 0, schedule: () => () => undefined });
    store.connect(port);
    const keys: (string | undefined)[] = [];
    const draw = () => keys.push(applySwitch(snapshot(shown), store.view()).chatKey);
    draw();
    const done = store.switchTo("codex", null);
    draw();
    await done;
    draw();
    // The account pick next (another profile of a family is another harness id to acpmux).
    await store.switchTo("claude-work", null);
    draw();
    expect(opened.length).toBeGreaterThanOrEqual(2);
    expect(new Set(keys)).toEqual(new Set(["a"]));
  });

  test("a start from a chat with history is a new chat, not this one", async () => {
    let shown: string | undefined = "h";
    const port = {
      turnRunning: () => false,
      shown: () => (shown ? { sessionId: shown, harness: "claude", empty: false } : undefined),
      create: async () => "n",
      leave: () => {
        shown = undefined;
      },
      open: async (sessionId: string) => {
        shown = sessionId;
        return sessionId;
      },
      attached: async () => true,
      send: async () => undefined,
      setModel: async () => undefined,
      setMode: async () => undefined,
      setConfig: async () => undefined,
      discard: () => undefined,
      prewarm: () => undefined,
      prewarmSupported: () => false,
    } satisfies SwitchPort;
    const store = new HarnessSwitch({ now: () => 0, schedule: () => () => undefined });
    store.connect(port);
    await store.switchTo("codex", null);
    expect(applySwitch(snapshot("n", "codex"), store.view()).chatKey).toBe("n");
  });

  test("a fork on send continues the chat (chat.switchModel)", () => {
    const store = new HarnessSwitch({ now: () => 0, schedule: () => () => undefined });
    expect(applySwitch(snapshot("a"), store.view()).chatKey).toBe("a");
    store.continued("a", "f");
    expect(applySwitch(snapshot("f"), store.view()).chatKey).toBe("a");
  });
});
