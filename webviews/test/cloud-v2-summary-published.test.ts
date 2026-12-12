// l10n-allow-file: test fixtures, not shipped UI.
// A Cloud v2 start refused with a code showed the bridge's words and no card (2026-12-05). The bridge says its
// state on the chat (`session_info_update`, `_meta["cmux.cloud"]`) and the client kept it on its own summary, but
// the summary it publishes to the page was built field by field without it: every reader in the page (the refused
// start's card, the start stages, the machine's terminal and browser routes) read nothing.
import { expect, test } from "bun:test";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";

const CHAT = "0190a000-0000-7000-8000-0000000000d7";
const START = Date.UTC(2026, 11, 5, 9, 0, 0);
const cloud = (seq: number, meta: Record<string, unknown>) => ({
  sessionId: CHAT,
  seq,
  at: START + seq * 1000,
  dir: "in",
  kind: "session_info_update",
  msg: {
    method: "session/update",
    params: {
      sessionId: CHAT,
      update: { sessionUpdate: "session_info_update", _meta: { "cmux.cloud": { backend: "v2", ...meta } } },
    },
  },
});

function fakeDaemon(history: Record<string, unknown>[]) {
  let socket: any;
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/x",
    title: "x",
    harness: "cloud-v2",
    family: "claude",
    status: "ready",
    turnCount: 1,
    updatedAt: START,
  };
  const lastSeq = () => Number(history.at(-1)?.seq ?? 0);
  const answer = (method: string) => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session] };
      case "_acpmux/attach":
        return { session, lastSeq: lastSeq(), events: history, hasMore: false };
      case "_acpmux/events":
        return { events: [], hasMore: false, more: false, lastSeq: lastSeq() };
      default:
        return null;
    }
  };
  const open = () => {
    socket = {
      readyState: 1,
      send(raw: string) {
        const message = JSON.parse(raw);
        if (message.id !== undefined)
          queueMicrotask(() =>
            socket.onmessage?.({
              data: JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method) }),
            }),
          );
      },
      close() {},
    };
    queueMicrotask(() => socket.onopen?.());
    return socket as WebSocket;
  };
  const push = (event: Record<string, unknown>) => {
    history.push(event);
    socket.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }) });
  };
  return { open, push };
}

test("the page's summary carries what the Cloud v2 bridge says on the chat", async () => {
  const daemon = fakeDaemon([]);
  let summary: any;
  await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", sessionId: CHAT },
    (snapshot: any) => (summary = snapshot.summary),
    undefined,
    daemon.open,
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(summary?.cloudV2).toBeUndefined();

  daemon.push(cloud(1, { admitted: true, threadId: "th_1", status: "starting", stage: "machine" }));
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(summary?.cloudV2?.stage).toBe("machine");

  daemon.push(
    cloud(2, {
      threadId: "th_1",
      status: "error",
      refusal: {
        code: "cloud_setup_required",
        message: "Claude is not set up for Cloud",
        details: { family: "claude" },
      },
    }),
  );
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(summary?.cloudV2?.refusal?.code).toBe("cloud_setup_required");
});
