import { expect, test } from "bun:test";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";

test("harnessHealthRows coalesces concurrent unrefreshed boot requests into one RPC, while refresh sends fresh", async () => {
  const sent: Array<{ id: number; method: string; params: Record<string, unknown> }> = [];
  let replyLater: ((harnesses: unknown[]) => void) | undefined;
  let socketOnMessage: ((event: { data: string }) => void) | undefined;

  const client = await AcpmuxDirectClient.connect(
    { protocolVersion: 1, transport: "acpmux-websocket", endpoint: "ws://127.0.0.1:1/", token: "t", newSession: true },
    () => undefined,
    undefined,
    () => {
      const ws = {
        readyState: 1,
        binaryType: "arraybuffer",
        onopen: undefined as (() => void) | undefined,
        onmessage: undefined as ((event: { data: string }) => void) | undefined,
        onclose: undefined as (() => void) | undefined,
        onerror: undefined as (() => void) | undefined,
        send(raw: string) {
          const msg = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, unknown> };
          if (msg.id === undefined) return;
          sent.push({ id: msg.id, method: msg.method, params: msg.params ?? {} });
          if (msg.method === "initialize") {
            queueMicrotask(() =>
              socketOnMessage?.({
                data: JSON.stringify({
                  jsonrpc: "2.0",
                  id: msg.id,
                  result: {
                    protocolVersion: 1,
                    _meta: { acpmux: { origin: "local", extensions: [], operations: [] } },
                  },
                }),
              }),
            );
          } else if (msg.method === "_acpmux/watch") {
            queueMicrotask(() =>
              socketOnMessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { sessions: [] } }) }),
            );
          } else if (msg.method === "_acpmux/status") {
            queueMicrotask(() =>
              socketOnMessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: {} }) }),
            );
          } else if (msg.method === "_acpmux/harness/health") {
            const id = msg.id;
            if (msg.params?.refresh) {
              queueMicrotask(() =>
                socketOnMessage?.({
                  data: JSON.stringify({
                    jsonrpc: "2.0",
                    id,
                    result: { harnesses: [{ id: "claude", auth: "refreshed" }] },
                  }),
                }),
              );
            } else {
              replyLater = (harnesses) =>
                socketOnMessage?.({
                  data: JSON.stringify({ jsonrpc: "2.0", id, result: { harnesses } }),
                });
            }
          }
        },
        close() {
          this.readyState = 3;
        },
      };
      queueMicrotask(() => {
        socketOnMessage = ws.onmessage;
        ws.onopen?.();
      });
      return ws as unknown as WebSocket;
    },
  );

  try {
    sent.length = 0;
    const p1 = client.harnessHealthRows();
    const p2 = client.harnessHealthRows();
    const p3 = client.harnessHealth("claude");
    const healthCalls = sent.filter((m) => m.method === "_acpmux/harness/health");
    expect(healthCalls).toHaveLength(1);

    replyLater?.([{ id: "claude", auth: "signedIn" }]);
    const [r1, r2, r3] = await Promise.all([p1, p2, p3]);
    expect(r1).toEqual([{ id: "claude", auth: "signedIn" }]);
    expect(r2).toEqual([{ id: "claude", auth: "signedIn" }]);
    expect(r3).toEqual({ id: "claude", auth: "signedIn" });

    // A refresh call always issues its own RPC and never reuses the unrefreshed cache.
    const refreshed = await client.harnessHealthRows({ refresh: true });
    expect(refreshed).toEqual([{ id: "claude", auth: "refreshed" }]);
    expect(sent.filter((m) => m.method === "_acpmux/harness/health")).toHaveLength(2);
  } finally {
    client.close();
  }
});
