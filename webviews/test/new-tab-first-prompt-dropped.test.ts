// l10n-allow-file: test fixture prompts, not shipped UI.
// https://github.com/manaflow-ai/cmux/issues/74469: from the New Tab composer, a new chat opened
// blank and its first prompt never went; the person had to type it again. acpmux started the
// session and applied the picks (effort, mode), but no `session/prompt` came and the host's prompt
// journal never saw the prompt.
//
// The send waits on the chat's handoff read (direct.ts `sendNow`). The new chat's own attach selects
// the same chat again while that read is out (`startAttachReads`), and the read gave up on any
// reselection: the handoff stayed not ready and the send threw "not open". The harness switch only
// passed that error on to the New Tab page's send, which had already left, so the prompt was gone
// without a word.
import { expect, test } from "bun:test";
import { HandoffClient } from "../src/agent-session/acpmux/handoff/client";
import { HarnessSwitch, type SwitchPort } from "../src/agent-session/acpmux/harnessSwitch";

test("a handoff read the same chat's attach reselects mid-read still ends ready", async () => {
  const answers: Array<(value: unknown) => void> = [];
  const client = new HandoffClient(
    () => new Promise((resolve) => answers.push(resolve)),
    () => undefined,
  );
  client.select("s1");
  // The send's read goes out, then the chat's attach selects it again and reads too.
  const sendRead = client.refresh();
  client.select("s1");
  answers[0](null);
  await Promise.resolve();
  // Not ready on the first answer: it was read for the earlier selection.
  expect(client.state.ready).not.toBe(true);
  // The send's read asks again for the chat now selected, and ends ready.
  await new Promise((resolve) => setTimeout(resolve, 0));
  answers[1]?.(null);
  await sendRead;
  expect(client.state.ready).toBe(true);
});

test("a handoff read for a chat no longer selected stays out of the new selection", async () => {
  const answers: Array<(value: unknown) => void> = [];
  const client = new HandoffClient(
    () => new Promise((resolve) => answers.push(resolve)),
    () => undefined,
  );
  client.select("s1");
  const read = client.refresh();
  client.select("s2");
  answers[0](null);
  await read;
  expect(answers.length).toBe(1);
  expect(client.state.ready).not.toBe(true);
});

function port(send: SwitchPort["send"]): SwitchPort {
  return {
    turnRunning: () => false,
    shown: () => undefined,
    create: async () => "s1",
    leave: () => undefined,
    open: async (sessionId) => sessionId,
    send,
    setModel: async () => undefined,
    setMode: async () => undefined,
    setConfig: async () => undefined,
    discard: () => undefined,
    prewarm: () => undefined,
    prewarmSupported: () => false,
  };
}

async function startAndSend(send: SwitchPort["send"]) {
  const harnessSwitch = new HarnessSwitch();
  const restored: string[] = [];
  const notices: string[] = [];
  harnessSwitch.setHandlers({ restore: (text) => restored.push(text), notice: (text) => notices.push(text) });
  harnessSwitch.connect(port(send));
  // The New Tab start: chat.new and chat.send in the same turn, the prompt queued on the start.
  const started = harnessSwitch.switchTo("claude", "/Users/you/project");
  const sent = harnessSwitch.send("what is two plus two", [], undefined, "p1", true);
  expect(sent).toBeDefined();
  const failed = sent!.then(
    () => undefined,
    (reason: unknown) => reason,
  );
  await expect(started).resolves.toBe("s1");
  const error = await failed;
  return { restored, notices, error };
}

test("a New Tab first prompt acpmux never took goes back to the composer with why, never vanishes", async () => {
  const { restored, notices, error } = await startAndSend(async () => {
    throw new Error("The chat is not open.");
  });
  expect(restored).toEqual(["what is two plus two"]);
  expect(notices.length).toBe(1);
  // Back in the composer: the sender restores nothing again.
  expect((error as { handedBack?: unknown }).handedBack).toBe(true);
});

test("a New Tab first prompt acpmux took stays the transcript's, never back in the composer", async () => {
  const { restored, error } = await startAndSend(async () => {
    throw Object.assign(new Error("turn failed"), { taken: true });
  });
  expect(restored).toEqual([]);
  expect((error as { handedBack?: unknown }).handedBack).toBeUndefined();
});

test("a New Tab first prompt kept as a failed row stays that row, never also in the composer", async () => {
  const { restored } = await startAndSend(async () => {
    throw Object.assign(new Error("refused"), { failedRow: "local-p1" });
  });
  expect(restored).toEqual([]);
});

test("a New Tab first prompt the host journal resends stays out of the composer", async () => {
  const { restored } = await startAndSend(async () => {
    throw Object.assign(new Error("lost"), { lostPrompt: { sessionId: "s1", promptId: "p1" } });
  });
  expect(restored).toEqual([]);
});
