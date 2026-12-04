import { expect, test } from "bun:test";
import { cloudStartNotReady, readyGatedCloudCall, type CloudServed } from "./cloudServed";
import { startCloudChat } from "./cloudRun";
import { CLOUD_SETUP_REQUIRED, readCloudSetupNeed } from "./cloudSetup";

// cmux#69377: Claude was pickable and sendable on Cloud with no Claude set up for Cloud, and the chat said so only
// after the host's planner read every machine's login and the team's gateway. The picker and the send now read one
// readiness: an agent the picker shows as not set up is refused at once with the host's own Set up Cloud answer.

const noClaude: CloudServed = {
  runnableFamilies: ["claude", "codex"],
  families: { claude: false, codex: true },
  reasons: { claude: "none" },
};

test("a send on an agent with no connection serving Cloud needs set up, naming the family, model and machine", () => {
  expect(cloudStartNotReady(noClaude, { harness: "claude", model: "claude-opus-5-5" })).toEqual({
    family: "claude",
    model: "claude-opus-5-5",
  });
  // No harness: the host starts Claude Code.
  expect(cloudStartNotReady(noClaude, { machine: "vm_a" })).toEqual({ family: "claude", machine: "vm_a" });
  // A Claude profile maps to its family, as the host's CloudSetup.family(of:).
  expect(cloudStartNotReady(noClaude, { harness: "claude-work" })?.family).toBe("claude");
});

test("ready, pending, unread and set up resends all go to the host", () => {
  expect(cloudStartNotReady(noClaude, { harness: "codex" })).toBeUndefined();
  // OpenCode and pi need no connection.
  expect(cloudStartNotReady(noClaude, { harness: "opencode" })).toBeUndefined();
  // Readiness not read (an older host, a read that failed): nothing held back.
  expect(cloudStartNotReady(undefined, { harness: "claude" })).toBeUndefined();
  // A family the host has not decided.
  expect(cloudStartNotReady({ runnableFamilies: ["claude"], families: {} }, { harness: "claude" })).toBeUndefined();
  // The resend after Set up: the host's kept click decides it.
  expect(cloudStartNotReady(noClaude, { harness: "claude", signedIn: true })).toBeUndefined();
  // A pending endpoint harness is the host's to start.
  expect(cloudStartNotReady({ ...noClaude, pendingHarnesses: ["claude"] }, { harness: "claude" })).toBeUndefined();
});

test("the gated start fails at once with the Set up Cloud card's answer, never calling the host", async () => {
  const calls: string[] = [];
  let rereads = 0;
  const call = readyGatedCloudCall(
    async (method) => {
      calls.push(method);
      return {};
    },
    () => noClaude,
    () => (rereads += 1),
  );
  const answer = await startCloudChat(call, { task: "1+1", home: true, harness: "claude", model: "claude-opus-5-5" });
  expect(calls).toEqual([]);
  expect(rereads).toBe(1);
  expect(answer.ok).toBe(false);
  if (answer.ok) return;
  expect(answer.code).toBe(CLOUD_SETUP_REQUIRED);
  // The card reads the need as it reads the host's.
  expect(readCloudSetupNeed(answer.details)).toEqual({ family: "claude", model: "claude-opus-5-5" });
});

test("a ready agent, another method, or a set up resend reach the host", async () => {
  const calls: string[] = [];
  const call = readyGatedCloudCall(
    async (method) => {
      calls.push(method);
      return {};
    },
    () => noClaude,
  );
  expect((await startCloudChat(call, { task: "hi", home: true, harness: "codex" })).ok).toBe(true);
  expect((await startCloudChat(call, { task: "hi", home: true, harness: "claude", signedIn: true })).ok).toBe(true);
  await call("cloud.setup.state", {});
  expect(calls).toEqual(["cloud.startChat", "cloud.startChat", "cloud.setup.state"]);
});
