import { expect, test } from "bun:test";
import { clearHeldFork, heldFork, holdFork, sendHeldFork, type HeldForkParams } from "./forkHold";

test("a held fork send carries the chat that owned the message before reconnect", async () => {
  const source = "held-source";
  let release: () => void = () => undefined;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const requests: HeldForkParams[] = [];
  const sent: string[] = [];
  holdFork({ sessionId: source, harness: "codex", model: "gpt", effort: "high" });
  try {
    const pending = sendHeldFork(source, {
      fork: async (params) => {
        await gate;
        requests.push(params);
        return "child";
      },
      sent: (id) => sent.push(id),
    });
    release();
    expect(await pending).toBe("child");
    expect(requests).toEqual([
      { expectedSessionId: source, harness: "codex", model: "gpt", effort: "high" },
    ]);
    expect(sent).toEqual([source]);
    expect(heldFork(source)).toBeUndefined();
  } finally {
    clearHeldFork(source);
  }
});

test("a stale held fork refusal keeps the message owner's pick and draft", async () => {
  const source = "old-chat";
  const pick = { sessionId: source, harness: "codex" };
  let selected = source;
  let release: () => void = () => undefined;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const sent: string[] = [];
  const forked: string[] = [];
  holdFork(pick);
  try {
    const pending = sendHeldFork(source, {
      fork: async (params) => {
        await gate;
        if (params.expectedSessionId !== selected) throw new Error("source changed");
        forked.push(selected);
        return "child";
      },
      sent: (id) => sent.push(id),
    });
    selected = "other-chat";
    release();
    expect(pending).toBeDefined();
    await expect(pending!).rejects.toThrow("source changed");
    expect(forked).toEqual([]);
    expect(sent).toEqual([]);
    expect(heldFork(source)).toEqual(pick);
  } finally {
    clearHeldFork(source);
  }
});
