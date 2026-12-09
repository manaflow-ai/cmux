import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import { test } from "node:test";
import { WebSocketTransport as RawTransport } from "../src/raw/websocket-transport.js";
import { WebSocketTransport as ResourceTransport } from "../src/websocket-transport.js";

class FakeSocket extends EventEmitter {
  static latest: FakeSocket;
  readonly sent: string[] = [];
  readyState = 0;

  constructor() {
    super();
    FakeSocket.latest = this;
  }

  send(json: string): void {
    this.sent.push(json);
  }

  close(): void {
    this.readyState = 3;
    this.emit("close");
  }
}

for (const { Transport, errorName } of [
  { Transport: ResourceTransport, errorName: "CmuxConnectionError" },
  { Transport: RawTransport, errorName: "Error" },
]) {
  test(`${errorName} WebSocket queue preserves byte limits and dispatch order`, () => {
    const transport = new Transport("ws://example.test", {
      authToken: "token",
      WebSocket: FakeSocket,
      maxPendingBytes: 7,
    });
    const socket = FakeSocket.latest;
    transport.sendCancellable("one", () => transport.send("é"));
    const cancel = transport.sendCancellable("éé", () => assert.fail("cancelled frame dispatched"));
    assert.throws(() => transport.send("x"), {
      name: errorName,
      message: "pending WebSocket message buffer is full",
    });
    cancel();
    transport.sendCancellable("x", () => assert.fail("vetoed frame dispatched"), () => false);
    transport.send("two");

    socket.readyState = 1;
    socket.emit("open");
    assert.deepEqual(socket.sent, ['{"auth":{"token":"token"}}', "one", "two", "é"]);
  });
}
