import { afterEach, beforeEach, expect, test } from "bun:test";
import { DaemonSocket, operationProtocolMajor, speaksOperationProtocol } from "../src/pages/shared/daemonSocket";

// RFD 0246 rule 2: the operation envelope is read by its major's window, not by string equality;
// rule 7: an answer outside the window is a typed failure, never a hang.

class Socket {
  static OPEN = 1;
  static latest: Socket;
  readyState = Socket.OPEN;
  sent: string[] = [];
  listeners = new Map<string, ((event: Record<string, unknown>) => void)[]>();
  constructor(_url: string) {
    Socket.latest = this;
  }
  addEventListener(type: string, listener: (event: Record<string, unknown>) => void) {
    this.listeners.set(type, [...(this.listeners.get(type) ?? []), listener]);
  }
  emit(type: string, event: Record<string, unknown> = {}) {
    for (const listener of this.listeners.get(type) ?? []) listener(event);
  }
  frame(value: unknown) {
    this.emit("message", { data: JSON.stringify(value) });
  }
  send(data: string) {
    this.sent.push(data);
  }
  close() {
    this.readyState = 3;
    this.emit("close", { code: 1000 });
  }
}

const scope = globalThis as Record<string, unknown>;
const saved = scope.WebSocket;
beforeEach(() => {
  scope.WebSocket = Socket;
});
afterEach(() => {
  Socket.latest?.close();
  scope.WebSocket = saved;
});

async function connected() {
  const connecting = DaemonSocket.connect("ws://localhost", { origin: true });
  const socket = Socket.latest;
  socket.emit("open");
  await Promise.resolve();
  const probe = JSON.parse(socket.sent.at(-1) ?? "{}");
  socket.frame({ id: probe.id, ok: true, data: { capabilities: [] } });
  return { client: await connecting, socket };
}

test("the envelope major parses; anything else is not an operation envelope", () => {
  expect(operationProtocolMajor("cmux.protocol/2")).toBe(2);
  expect(operationProtocolMajor("cmux.protocol/3")).toBe(3);
  expect(operationProtocolMajor("cmux.protocol/x")).toBeNull();
  expect(operationProtocolMajor(2)).toBeNull();
  expect(speaksOperationProtocol("cmux.protocol/2")).toBe(true);
  expect(speaksOperationProtocol("cmux.protocol/1")).toBe(false);
});

test("a daemon answering in the current envelope resolves the operation", async () => {
  const { client, socket } = await connected();
  const answer = client.operation("workspace.list", {});
  const request = JSON.parse(socket.sent.at(-1)!);
  socket.frame({ protocol: "cmux.protocol/2", type: "response", id: request.id, ok: true, result: { n: 1 } });
  await expect(answer).resolves.toEqual({ n: 1 });
});

test("an answer outside the window rejects with version.incompatible instead of hanging", async () => {
  const { client, socket } = await connected();
  const answer = client.operation("workspace.list", {});
  const request = JSON.parse(socket.sent.at(-1)!);
  socket.frame({ protocol: "cmux.protocol/1", type: "response", id: request.id, ok: true, result: {} });
  await expect(answer).rejects.toMatchObject({ code: "version.incompatible" });
});
