import { expect, test } from "bun:test";
import { HarnessSwitch, type SwitchPort } from "../src/agent-session/acpmux/harnessSwitch";

// 2026-12-03: a Fable 5.2 fork of an Opus 5.5 chat was switched back to Opus while its agent
// started. `session/set_model` named whatever chat the pane showed when it went out, not the chat
// the pick was made in, so a pick made against the Opus chat landed on the fork once the pane moved
// to it. A live pick names its own chat.

test("a live model pick goes to the chat it was made in, not the one shown when it is sent", async () => {
  const sent: { model: string; sessionId?: string }[] = [];
  const port: SwitchPort = {
    turnRunning: () => false,
    // The pane already moved to the fork.
    shown: () => ({ sessionId: "fork", harness: "claude", model: "claude-fable-5-2", empty: false }),
    create: async () => undefined,
    leave: () => undefined,
    open: async (sessionId) => sessionId,
    send: async () => undefined,
    setModel: async (model, sessionId) => {
      sent.push({ model, ...(sessionId ? { sessionId } : {}) });
    },
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  };
  const harnessSwitch = new HarnessSwitch();
  harnessSwitch.connect(port);
  await expect(
    harnessSwitch.pickModel("claude-opus-5-5", { sessionId: "parent", model: "claude-sonnet-5-5" }),
  ).resolves.toBe(true);
  expect(sent).toEqual([{ model: "claude-opus-5-5", sessionId: "parent" }]);
});
