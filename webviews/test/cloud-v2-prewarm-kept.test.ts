// l10n-allow-file: test fixtures, not shipped UI.
// Typing in a Cloud v2 draft never made a standby in a real build (2026-12-05): the bridge answers
// `cloud_prewarm` at once and asks the backend afterwards, and the page ended the ask's hidden session with the
// answer, which stopped the bridge before it had asked. The prewarm ask keeps its session a while.
import { expect, jest, test } from "bun:test";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";

// No host in a test: the gesture ticket is refused, as for a key with no press left.
(globalThis as any).window ??= {
  webkit: { messageHandlers: {} },
  addEventListener() {},
  removeEventListener() {},
  setTimeout,
  clearTimeout,
};

const CHAT = "0190a000-0000-7000-8000-0000000000d8";
const HIDDEN = "0190a000-0000-7000-8000-0000000000d9";

function fakeDaemon() {
  const calls: string[] = [];
  const answer = (method: string) => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [] };
      case "session/new":
        return { sessionId: HIDDEN };
      case "_acpmux/events":
        return { events: [], hasMore: false, more: false, lastSeq: 0 };
      default:
        return {};
    }
  };
  const open = () => {
    const socket: any = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw);
        calls.push(message.method);
        // Answers in a promise job, which no fake clock holds back.
        if (message.id !== undefined)
          void Promise.resolve().then(() =>
            socket.onmessage?.({
              data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }),
            }),
          );
      },
      close() {},
    };
    void Promise.resolve().then(() => socket.onopen?.());
    return socket as WebSocket;
  };
  return { open, calls };
}

const connect = (daemon: ReturnType<typeof fakeDaemon>) =>
  AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    () => {},
    undefined,
    daemon.open,
  );

test("an ask that keeps its session ends it only after the keep", async () => {
  const daemon = fakeDaemon();
  const client = await connect(daemon);
  // The keep's length is the behavior: the test holds its clock.
  jest.useFakeTimers();
  try {
    await client.cloudV2Ask("cloud-v2", "cloud_prewarm", "md:claude", 60);
    expect(daemon.calls).toContain("session/set_config_option");
    expect(daemon.calls).not.toContain("_acpmux/kill");
    jest.advanceTimersByTime(59);
    expect(daemon.calls).not.toContain("_acpmux/kill");
    // The kill is no read, so it goes out in the keep's own timer callback.
    jest.advanceTimersByTime(1);
    expect(daemon.calls).toContain("_acpmux/kill");
  } finally {
    jest.useRealTimers();
  }
});

test("an ask with no keep ends its session with the answer", async () => {
  const daemon = fakeDaemon();
  const client = await connect(daemon);
  await client.cloudV2Ask("cloud-v2", "cloud_machines", "list");
  // Sent before the answer reaches the caller: the ask ends its session in its own `finally`.
  expect(daemon.calls).toContain("_acpmux/kill");
});
