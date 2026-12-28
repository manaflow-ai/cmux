// l10n-allow-file: test fixture relay refusals, not shipped UI.
// cmux#55066: the web update served NIGHTLY a3a24c8 a page newer than its relay. The page's
// `_acpmux/attach` carried `attending` (#52780), which that relay's params rule did not know, and it
// refused every chat's open: "cmux blocked opening this chat" over a blank chat, Retry failing the same
// way. The relay's own frame (AcpmuxPaneMethods.refusal) names the key in `data.detail`. The page sends
// the request again without the key, as a relay from #49717 on drops it, and the chat opens.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { canRelayInference, hasInferenceMode, unknownParamRefused, withoutParam } from "./relaySkew";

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

const turns = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

/// NIGHTLY a3a24c8's params rule for the methods a chat's open sends (AcpmuxPaneMethods+Params.swift at a3a24c8).
const OLD_RULE: Record<string, readonly string[]> = {
  "_acpmux/attach": [
    "sessionId",
    "limit",
    "maxBytes",
    "kinds",
    "eventStream",
    "visible",
    "waitLogs",
    "settled",
    "hold",
    "afterSeq",
  ],
  "_acpmux/view": ["sessionId", "visible"],
};

test("a pinned inference request needs support on every hop and is never retried with fewer fields", () => {
  const current = new Set(["inferenceMode"]);
  const old = new Set<string>();
  const bridge = { transport: "acpmux-bridge" } as const;
  const host = { ...bridge, inferenceModeRelay: true };
  expect(canRelayInference(bridge, current)).toBe(false);
  expect(canRelayInference(host, old)).toBe(false);
  expect(canRelayInference(host, current)).toBe(true);
  expect(canRelayInference({ transport: "acpmux-websocket" }, current)).toBe(true);
  expect(canRelayInference({ transport: "acpmux-websocket" }, old)).toBe(false);
  expect(hasInferenceMode({ _meta: { acpmux: { harness: "claude" } } })).toBe(false);
  for (const inferenceMode of ["free", "free_zdr", "zdr", null]) {
    const params = { modelId: "particle", _meta: { acpmux: { inferenceMode } } };
    expect(hasInferenceMode(params)).toBe(true);
    for (const key of ["_meta", "modelId"]) {
      const refusal = { code: "transport.intent_invalid", detail: `unknown param "${key}"` };
      expect(unknownParamRefused(refusal, params)).toBeUndefined();
    }
  }
});

/// The relay's refusal frame for request `id` (AcpmuxPaneMethods.refusal), naming the first unknown key.
function refusal(id: number, method: string, key: string): string {
  return JSON.stringify({
    jsonrpc: "2.0",
    id,
    error: {
      code: -32601,
      message: "Refused by the cmux host",
      data: { code: "transport.intent_invalid", origin: "native", method, detail: `unknown param "${key}"` },
    },
  });
}

test("the connected client sends a pinned start only through a compatible relay and daemon", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { cloudInference } = await import("./cloudV2Inference");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const model = "particle-ai/particle-1";
  for (const [transport, relay, daemon, expected] of [
    ["acpmux-bridge", true, true, "chat.inference.new"],
    ["acpmux-websocket", false, true, "session/new"],
    ["acpmux-bridge", false, true, undefined],
    ["acpmux-bridge", true, false, undefined],
    ["acpmux-websocket", false, false, undefined],
  ] as const) {
    const socket = new MockAcpmuxSocket(() => Promise.resolve());
    await turns();
    const send = socket.send.bind(socket);
    const starts: { method: string; params: unknown }[] = [];
    socket.send = (raw) => {
      const request = JSON.parse(raw);
      if (request.method === "initialize") {
        const acpmux = { origin: "local", features: daemon ? ["inferenceMode"] : [] };
        const result = { protocolVersion: 1, _meta: { acpmux } };
        const data = JSON.stringify({ jsonrpc: "2.0", id: request.id, result });
        queueMicrotask(() => socket.onmessage?.({ data }));
        return;
      }
      if (request.method === "session/new" || request.method === "chat.inference.new") {
        starts.push(request);
        return send(JSON.stringify({ ...request, method: "session/new" }));
      }
      send(raw);
    };
    const client = await AcpmuxDirectClient.connect(
      { ...mockHost, sessionId: undefined, newSession: true, transport, inferenceModeRelay: relay || undefined },
      () => {},
      undefined,
      () => {
        queueMicrotask(() => socket.onopen?.());
        return socket as unknown as WebSocket;
      },
    );
    try {
      // A remembered Cloud choice can reach the client before the picker is opened.
      // An old account catalog is no authority to start it as an ordinary agent.
      for (const state of ["cold", "unavailable"]) {
        if (state === "unavailable") cloudInference.hear({ "cmux.cloud": { inference: { state } } });
        await expect(
          client.startSession("cloud-v2", undefined, undefined, undefined, true, "claude/" + model),
        ).rejects.toThrow();
        expect(starts).toHaveLength(0);
      }
      cloudInference.hear({
        "cmux.cloud": {
          inference: {
            state: "included",
            offer: [
              { id: "p", agent: "claude", provider: "Particle", name: "Particle-1", model, rank: 0, tier: "zdr" },
            ],
          },
        },
      });
      await expect(
        client.startSession("cloud-v2", undefined, undefined, undefined, true, "claude/" + model),
      ).rejects.toThrow();
      expect(starts).toHaveLength(0);
      cloudInference.pinHandedCloudMode("claude", model, "zdr");
      const start = client.startSession("cloud-v2", undefined, undefined, undefined, true, "claude/" + model);
      if (expected) {
        expect(await start).toBeTruthy();
        expect(starts).toHaveLength(1);
        expect(starts[0]).toMatchObject({
          method: expected,
          params: { _meta: { acpmux: { harness: "cloud-v2", model: "claude/" + model, inferenceMode: "zdr" } } },
        });
      } else {
        await expect(start).rejects.toThrow();
        expect(starts).toHaveLength(0);
      }
      // An unrelated start on the same connection still uses ordinary ACP.
      expect(await client.startSession("claude")).toBeTruthy();
      expect(starts.at(-1)?.method).toBe("session/new");
      expect(starts.at(-1)?.params).not.toHaveProperty("_meta.acpmux.inferenceMode");
    } finally {
      cloudInference.resetForTests();
      client.close();
    }
  }
});

test("a chat opens through a relay older than its page, which refuses the page's new attach key", async () => {
  const { AcpmuxDirectClient } = await import("./direct");
  const { MockAcpmuxSocket, mockHost } = await import("./mock");
  const socket = new MockAcpmuxSocket(() => Promise.resolve()) as unknown as {
    send: (raw: string) => void;
    onmessage: ((message: { data: string }) => void) | null;
    onopen: (() => void) | null;
  };
  await turns();
  const answer = socket.send.bind(socket);
  const refused: string[] = [];
  const attaches: Record<string, unknown>[] = [];
  socket.send = (raw) => {
    const request = JSON.parse(raw) as { id?: number; method: string; params?: Record<string, unknown> };
    const known = OLD_RULE[request.method];
    if (request.id !== undefined && known) {
      if (request.method === "_acpmux/attach") attaches.push(request.params ?? {});
      const unknown = Object.keys(request.params ?? {}).find((key) => !known.includes(key));
      if (unknown) {
        refused.push(`${request.method} ${unknown}`);
        queueMicrotask(() => socket.onmessage?.({ data: refusal(request.id!, request.method, unknown) }));
        return;
      }
    }
    answer(raw);
  };
  let painted = false;
  const errors: string[] = [];
  const client = await AcpmuxDirectClient.connect(
    mockHost,
    (snapshot) => {
      const state = snapshot as { rows?: unknown[]; error?: unknown };
      if (Array.isArray(state.rows) && state.rows.length > 0) painted = true;
      if (typeof state.error === "string" && state.error) errors.push(state.error);
    },
    undefined,
    () => {
      queueMicrotask(() => socket.onopen?.());
      return socket as unknown as WebSocket;
    },
  );
  try {
    for (let i = 0; i < 200 && !painted; i += 1) await turns();
    // Before the fix: every attach was refused and the chat never opened.
    expect(refused).toContain("_acpmux/attach attending");
    expect(painted).toBe(true);
    // The attach that opened it carried every key the older relay knows, and not the one it refused.
    const last = attaches.at(-1)!;
    expect(last).not.toHaveProperty("attending");
    expect(last).toMatchObject({ sessionId: mockHost.sessionId, eventStream: true });
    expect(errors.filter((error) => /blocked opening/.test(error))).toEqual([]);
  } finally {
    client.close();
  }
});

test("only a relay's unknown-param refusal of a key the request carries is sent again", () => {
  const params = { sessionId: "s", attending: true, visible: true };
  const refused = (detail: unknown, code = "transport.intent_invalid") => ({ code, detail });
  expect(unknownParamRefused(refused('unknown param "attending"'), params)).toBe("attending");
  expect(withoutParam(params, "attending")).toEqual({ sessionId: "s", visible: true });
  // Another code, another rule's words, a key it does not carry, or the session itself: refused as before.
  expect(unknownParamRefused(refused('unknown param "attending"', "transport.denied"), params)).toBeUndefined();
  expect(unknownParamRefused(refused("mode field outside set_mode"), params)).toBeUndefined();
  expect(unknownParamRefused(refused('unknown param "seenSeq"'), params)).toBeUndefined();
  expect(unknownParamRefused(refused('unknown param "sessionId"'), params)).toBeUndefined();
  expect(unknownParamRefused(new Error('unknown param "attending"'), params)).toBeUndefined();
});

// cmux#44792 F1: an attach without `hold` is a plain page, which the row store would read as its
// hold and discard. A refusal of `hold` reaches the caller, which falls to v1; other keys still drop.
test("a relay's unknown-param refusal of hold is never sent again without it", () => {
  const hold = { sessionId: "s", hold: true, eventStream: true, attending: true };
  const refused = (key: string) => ({ code: "transport.intent_invalid", detail: `unknown param "${key}"` });
  expect(unknownParamRefused(refused("hold"), hold)).toBeUndefined();
  expect(unknownParamRefused(refused("attending"), hold)).toBe("attending");
});
