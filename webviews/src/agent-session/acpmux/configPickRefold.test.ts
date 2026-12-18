// A config pick (effort, Fast, any harness option) the agent answered stays picked when the pane
// refolds its transcript. acpmux journals no `config_option_update` for a `session/set_config_option`
// it answered (Claude Code reports its options in the answer and again at its next `system/init`),
// and its `session_changed` rows carry no options, so the answer is the newest the pane knows. A
// refold (a peer copy dropped, a kept tail drawn, a journal rewind, a fed page) replays the chat's
// last `config_option_update`, the agent's report from before the pick, and must not take the chat
// back to the level it ran before (Austin 2026-12-04: effort Medium to High "reverts to Medium by
// itself").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import type { AcpmuxSnapshot } from "./model";

const dom = new JSDOM("<!doctype html>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const saved = {
  window: "window" in scope,
  document: "document" in scope,
  values: { window: scope.window, document: scope.document },
};

beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
});
afterAll(async () => {
  await settleReact();
  for (const key of ["window", "document"] as const)
    if (saved[key]) scope[key] = saved.values[key];
    else delete scope[key];
});

type Option = { id: string; name: string; category?: string; currentValue: string; options: { value: string }[] };
const options = (effort: string, fast: string): Option[] => [
  {
    id: "effort",
    name: "Reasoning",
    category: "thought_level",
    currentValue: effort,
    options: [{ value: "low" }, { value: "medium" }, { value: "high" }],
  },
  { id: "fast-mode", name: "Fast mode", currentValue: fast, options: [{ value: "off" }, { value: "on" }] },
];
const report = (effort: string, fast: string) => ({
  update: { sessionUpdate: "config_option_update", configOptions: options(effort, fast) },
});
const valueOf = (snapshot: AcpmuxSnapshot | undefined, id: string) =>
  snapshot?.summary?.configOptions?.find((option) => option.id === id)?.currentValue;

type MockSocket = {
  send(raw: string): void;
  emit(target: string, step: unknown): void;
  deliver(frame: unknown): void;
};
type Refolds = { rebuild(): void; emit(reason: string): void };

/// A chat open on the mock acpmux whose agent reported medium and Fast off as its turn started
/// (Claude Code's `system/init`), live. The mock answers `session/set_config_option` as acpmux does
/// for Claude Code: the agent's whole option list in the answer, no journal record, no options in
/// the chat's row.
async function openChat() {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve()) as unknown as MockSocket;
  const target = mockHost.sessionId!;
  let current = { effort: "medium", fast: "off" };
  const send = socket.send.bind(socket);
  socket.send = (raw: string) => {
    const request = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, any> };
    if (request.method !== "session/set_config_option") return send(raw);
    const { configId, value } = request.params ?? {};
    current = configId === "effort" ? { ...current, effort: value } : { ...current, fast: value };
    socket.deliver({
      jsonrpc: "2.0",
      id: request.id,
      result: { configOptions: options(current.effort, current.fast) },
    });
  };
  let latest: AcpmuxSnapshot | undefined;
  const wakes: Array<() => void> = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      latest = snapshot;
      for (const wake of wakes.splice(0)) wake();
    },
    undefined,
    () => socket as unknown as WebSocket,
  );
  /// The first snapshot `ready` takes: each one the pane draws wakes it (the test's own timeout bounds it).
  const drawn = async (ready: (snapshot: AcpmuxSnapshot | undefined) => boolean) => {
    while (!ready(latest)) await new Promise<void>((resolve) => wakes.push(resolve));
    return latest!;
  };
  await drawn((snapshot) => snapshot?.summary?.sessionId === target);
  socket.emit(target, report("medium", "off"));
  await drawn((snapshot) => valueOf(snapshot, "effort") === "medium");
  /// A refold, as each of `dropPeerCopy`, `drawKeptTail`, `dropPastJournal` and `feed` does.
  const refold = () => {
    const pane = client as unknown as Refolds;
    pane.rebuild();
    pane.emit("refold");
  };
  return { client, socket, target, drawn, refold, snapshot: () => latest };
}

test("an answered effort pick survives a transcript refold", async () => {
  const { client, drawn, refold, snapshot } = await openChat();
  try {
    await client.setConfig("effort", "high");
    await drawn((s) => valueOf(s, "effort") === "high");
    refold();
    expect(valueOf(snapshot(), "effort")).toBe("high");
  } finally {
    client.close?.();
  }
});

test("every answered option survives a refold, and the agent's newer report still wins", async () => {
  const { client, socket, target, drawn, refold, snapshot } = await openChat();
  try {
    await client.setConfig("fast-mode", "on");
    await drawn((s) => valueOf(s, "fast-mode") === "on");
    refold();
    expect(valueOf(snapshot(), "fast-mode")).toBe("on");
    expect(valueOf(snapshot(), "effort")).toBe("medium");
    // The agent's own later report (the next `system/init`, a change made elsewhere) is newer
    // than the answer and draws, and so does it after a refold.
    socket.emit(target, report("low", "off"));
    await drawn((s) => valueOf(s, "effort") === "low");
    expect(valueOf(snapshot(), "fast-mode")).toBe("off");
    refold();
    expect(valueOf(snapshot(), "effort")).toBe("low");
    expect(valueOf(snapshot(), "fast-mode")).toBe("off");
  } finally {
    client.close?.();
  }
});
