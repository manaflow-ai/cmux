import assert from "node:assert/strict";
import test from "node:test";
import { CmuxVersionIncompatibleError } from "../src/errors.js";
import { selectCurrent } from "../src/ids.js";
import { resourceProtocolMajor, speaksResourceProtocol } from "../src/resource-protocol.js";
import { Client } from "../src/resources.js";
import type { Transport } from "../src/transport.js";

// RFD 0246 rule 2: the resource envelope is read by its major's window, not by
// string equality; rule 7: a major outside it fails typed, naming who updates.

/** Answers every request in `protocol` and records nothing else. */
class EnvelopeTransport implements Transport {
  private message: (json: string) => void = () => {};
  constructor(private readonly protocol: string) {}
  send(json: string): void {
    const request = JSON.parse(json);
    queueMicrotask(() => this.message(JSON.stringify({
      protocol: this.protocol, type: "response", id: request.id,
      ok: false, error: { code: "operation.failed", message: "recorded", retryable: false, details: {} },
    })));
  }
  onMessage(handler: (json: string) => void): () => void { this.message = handler; return () => {}; }
  onClose(): () => void { return () => {}; }
  onError(): () => void { return () => {}; }
  close(): void {}
}

test("the envelope major parses; anything else is not an envelope", () => {
  assert.equal(resourceProtocolMajor("cmux.protocol/2"), 2);
  assert.equal(resourceProtocolMajor("cmux.protocol/3"), 3);
  assert.equal(resourceProtocolMajor("cmux.protocol/"), null);
  assert.equal(resourceProtocolMajor(2), null);
  assert.equal(speaksResourceProtocol("cmux.protocol/2"), true);
  assert.equal(speaksResourceProtocol("cmux.protocol/1"), false);
});

async function exportWith(protocol: string): Promise<unknown> {
  const client = new Client({ transport: new EnvelopeTransport(protocol) });
  try {
    await client.session(selectCurrent()).workspace(selectCurrent()).screen(selectCurrent()).exportLayout();
    return undefined;
  } catch (error) {
    return error;
  } finally {
    client.close();
  }
}

test("a server in the window answers normally", async () => {
  const error = await exportWith("cmux.protocol/2");
  assert.ok(error instanceof Error);
  assert.ok(!(error instanceof CmuxVersionIncompatibleError), String(error));
});

test("an older server outside the window fails typed: update the server", async () => {
  const error = await exportWith("cmux.protocol/1");
  assert.ok(error instanceof CmuxVersionIncompatibleError, String(error));
  assert.equal(error.update, "server");
  assert.equal(error.have, "cmux.protocol/1");
});

test("a newer server outside the window fails typed: update the client", async () => {
  const error = await exportWith("cmux.protocol/3");
  assert.ok(error instanceof CmuxVersionIncompatibleError, String(error));
  assert.equal(error.update, "client");
});
