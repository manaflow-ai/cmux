// l10n-allow-file: test fixtures.
import { describe, expect, test } from "bun:test";
import { AcpmuxDirectClient } from "../direct";
import type { AcpmuxSessionOffer } from "../model";
import { NativeError } from "../nativeError";
import { openStartedOffer } from "./openStartedOffer";

const OFFER: AcpmuxSessionOffer = {
  offerId: "offer-1",
  title: "Next speed wave",
  prompt: "Continue optimizing webviews hot paths.",
  cwd: "/Users/leoli/Projects/cmux",
  worktree: false,
};

describe("openStartedOffer", () => {
  test("dispatches chat.offer.open to open the started task in a new split or tab", async () => {
    const posted: { method: string; params?: Record<string, unknown> }[] = [];
    const opened = await openStartedOffer("child-42", {
      hasNativeHost: () => true,
      postNative: async (method, params) => {
        posted.push({ method, params });
      },
    });
    expect(opened).toBe(true);
    expect(posted).toEqual([{ method: "chat.offer.open", params: { sessionId: "child-42" } }]);
  });

  test("falls back to chat.sideChat when the host does not support chat.offer.open", async () => {
    const posted: { method: string; params?: Record<string, unknown> }[] = [];
    const opened = await openStartedOffer("child-42", {
      hasNativeHost: () => true,
      postNative: async (method, params) => {
        posted.push({ method, params });
        if (method === "chat.offer.open") throw new NativeError({ code: "unsupported" });
      },
    });
    expect(opened).toBe(true);
    expect(posted).toEqual([
      { method: "chat.offer.open", params: { sessionId: "child-42" } },
      { method: "chat.sideChat", params: { sessionId: "child-42" } },
    ]);
  });

  test("does not fall back when chat.offer.open is explicitly refused", async () => {
    const posted: string[] = [];
    const opened = await openStartedOffer("child-42", {
      hasNativeHost: () => true,
      postNative: async (method) => {
        posted.push(method);
        throw new NativeError({ code: "chat.offer.refused" });
      },
    });
    expect(opened).toBe(false);
    expect(posted).toEqual(["chat.offer.open"]);
  });

  test("returns false without posting when no native host is connected", async () => {
    const posted: string[] = [];
    const opened = await openStartedOffer("child-42", {
      hasNativeHost: () => false,
      postNative: async (method) => {
        posted.push(method);
      },
    });
    expect(opened).toBe(false);
    expect(posted).toEqual([]);
  });
});

describe("AcpmuxDirectClient.startOffer opened callback", () => {
  function makeClient(handlers: {
    newSession: () => Promise<any>;
    request: (method: string, params: Record<string, unknown>) => Promise<any>;
    promptUnseen: (sessionId: string, prompt: string) => Promise<void>;
    discard?: (sessionId: string) => void;
  }) {
    const client = Object.create(AcpmuxDirectClient.prototype) as any;
    client.newSession = handlers.newSession;
    client.request = handlers.request;
    client.promptUnseen = handlers.promptUnseen;
    client.discard = handlers.discard ?? (() => undefined);
    return client as AcpmuxDirectClient;
  }

  test("invokes opened after _acpmux/offer_respond and before sending the prompt", async () => {
    const trace: string[] = [];
    const client = makeClient({
      newSession: async () => {
        trace.push("session/new");
        return { sessionId: "child-9" };
      },
      request: async (method) => {
        trace.push(method);
        return {};
      },
      promptUnseen: async (sessionId) => {
        trace.push(`prompt:${sessionId}`);
      },
    });

    const child = await client.startOffer("parent-1", OFFER, OFFER.cwd, {}, async (sessionId) => {
      trace.push(`open:${sessionId}`);
    });

    expect(child).toBe("child-9");
    expect(trace).toEqual(["session/new", "_acpmux/offer_respond", "open:child-9", "prompt:child-9"]);
  });

  test("does not invoke opened when _acpmux/offer_respond fails", async () => {
    const trace: string[] = [];
    const client = makeClient({
      newSession: async () => ({ sessionId: "child-9" }),
      request: async (method) => {
        if (method === "_acpmux/offer_respond") throw new Error("offer already answered");
        return {};
      },
      promptUnseen: async () => {
        trace.push("prompt");
      },
      discard: (sessionId) => {
        trace.push(`discard:${sessionId}`);
      },
    });

    await expect(
      client.startOffer("parent-1", OFFER, OFFER.cwd, {}, () => {
        trace.push("open");
      }),
    ).rejects.toThrow("offer already answered");

    expect(trace).toEqual(["discard:child-9"]);
  });
});
