import { expect, test } from "bun:test";
import { clearHeldFork, heldFork, holdFork, holdForkMode, sendHeldFork } from "./forkHold";

function deferred() {
  let resolve: (id: string) => void = () => undefined;
  let reject: (error: Error) => void = () => undefined;
  const promise = new Promise<string>((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

for (const [kind, update] of [
  ["new model", (id: string) => holdFork({ sessionId: id, harness: "claude", model: "new-model" })],
  ["new permission mode", (id: string) => holdForkMode(id, "codex", "plan")],
] as const) {
  test(`an older successful fork preserves a ${kind} choice`, async () => {
    const id = `fork-supersession-${kind}`;
    const gate = deferred();
    const sent: string[] = [];
    holdFork({ sessionId: id, harness: "codex", model: "old-model", mode: "normal" });
    try {
      const pending = sendHeldFork(id, {
        fork: () => gate.promise,
        sent: (source) => sent.push(source),
      });
      update(id);
      const newer = heldFork(id);
      expect(newer).toBeDefined();
      gate.resolve("child");
      expect(await pending).toBe("child");
      expect(sent).toEqual([id]);
      expect(heldFork(id)).toBe(newer);
    } finally {
      clearHeldFork(id);
    }
  });
}

test("success consumes its unchanged pick without clearing another chat", async () => {
  const id = "fork-supersession-unchanged";
  const other = "fork-supersession-other";
  const gate = deferred();
  const sent: string[] = [];
  const otherPick = { sessionId: other, harness: "claude" };
  holdFork(otherPick);
  holdFork({ sessionId: id, harness: "codex" });
  try {
    const pending = sendHeldFork(id, {
      fork: () => gate.promise,
      sent: (source) => sent.push(source),
    });
    gate.resolve("child");
    expect(await pending).toBe("child");
    expect(heldFork(id)).toBeUndefined();
    expect(heldFork(other)).toBe(otherPick);
    expect(sent).toEqual([id]);
  } finally {
    clearHeldFork(id);
    clearHeldFork(other);
  }
});

test("a failed older fork preserves a newer pick and does not acknowledge the send", async () => {
  const id = "fork-supersession-failure";
  const gate = deferred();
  const sent: string[] = [];
  holdFork({ sessionId: id, harness: "codex" });
  try {
    const pending = sendHeldFork(id, {
      fork: () => gate.promise,
      sent: (source) => sent.push(source),
    });
    const newer = { sessionId: id, harness: "claude" };
    holdFork(newer);
    gate.reject(new Error("refused"));
    expect(pending).toBeDefined();
    await expect(pending!).rejects.toThrow("refused");
    expect(heldFork(id)).toBe(newer);
    expect(sent).toEqual([]);
  } finally {
    clearHeldFork(id);
  }
});
