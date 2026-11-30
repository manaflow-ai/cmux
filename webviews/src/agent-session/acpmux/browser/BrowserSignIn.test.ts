import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  browserSignInNeeded,
  clearBrowserDeviceIdentity,
  noteBrowserChatRefusal,
  openBrowserSignIn,
  setBrowserSignInLink,
  signOutBrowserDevice,
  subscribeBrowserSignIn,
} from "../browserDevice";

class FakeSocket {
  sent: { id: number; method: string; params: Record<string, unknown> }[] = [];
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onmessage: ((message: { data: unknown }) => void) | null = null;
  closed = false;
  constructor(
    readonly url: string,
    readonly protocols: string[],
    readonly answer: (method: string, params: Record<string, unknown>) => unknown,
  ) {
    queueMicrotask(() => this.onopen?.());
  }
  send(text: string) {
    const request = JSON.parse(text);
    this.sent.push(request);
    const reply = this.answer(request.method, request.params);
    queueMicrotask(() =>
      this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: request.id, ...(reply as object) }) }),
    );
  }
  close() {
    this.closed = true;
  }
}

const dom = new JSDOM("<!doctype html>", { url: "https://hub.example/app/", pretendToBeVisual: true });
const scope = globalThis as Record<string, unknown>;
const saved = { window: scope.window, document: scope.document };
beforeAll(() => {
  scope.window = dom.window;
  scope.document = dom.window.document;
  dom.window.document.documentElement.dataset.cmuxBrowserPane = "";
});
beforeEach(() => {
  clearBrowserDeviceIdentity();
  setBrowserSignInLink({ endpoint: "wss://hub.example/app/ws", token: "page-token" });
});
afterEach(() => {
  setBrowserSignInLink(undefined);
  clearBrowserDeviceIdentity();
});
afterAll(() => {
  for (const key of ["window", "document"] as const)
    if (saved[key] === undefined) delete scope[key];
    else scope[key] = saved[key];
});

describe("browser sign-in", () => {
  test("a device refusal on a browser pane with no device asks for sign-in, not a dead end", () => {
    let changes = 0;
    const stop = subscribeBrowserSignIn(() => changes++);
    noteBrowserChatRefusal("device.required");
    expect(browserSignInNeeded()).toBe("device.required");
    noteBrowserChatRefusal("device.revoked");
    expect(browserSignInNeeded()).toBe("device.revoked");
    noteBrowserChatRefusal("chat.not_found");
    expect(browserSignInNeeded()).toBe("device.revoked");
    expect(changes).toBe(2);
    stop();
  });

  test("email code sign-in enrolls this browser and clears the gate", async () => {
    signOutBrowserDevice();
    expect(browserSignInNeeded()).toBe("device.identity_required");
    let socket: FakeSocket | undefined;
    const flow = openBrowserSignIn((url, protocols) => {
      socket = new FakeSocket(url, protocols, (method) =>
        method === "_acpmux/browser_sign_in_start"
          ? { result: {} }
          : { result: { accessToken: "access", publicKey: "AAAA" } },
      );
      return socket as unknown as WebSocket;
    });
    await flow.start(" person@example.com ");
    expect(socket?.url).toBe("wss://hub.example/app/ws");
    const start = socket!.sent[0]!;
    expect(start.method).toBe("_acpmux/browser_sign_in_start");
    expect(start.params.email).toBe("person@example.com");
    expect(atob(String(start.params.publicKey)).length).toBe(32);
    await flow.complete("123456");
    expect(socket!.sent[1]).toMatchObject({ method: "_acpmux/browser_sign_in_complete", params: { code: "123456" } });
    expect(browserSignInNeeded()).toBeUndefined();
    expect(socket!.closed).toBe(true);
  });

  test("a refused code keeps the gate and reports the daemon's reason", async () => {
    signOutBrowserDevice();
    const flow = openBrowserSignIn(
      (url, protocols) =>
        new FakeSocket(url, protocols, (method) =>
          method === "_acpmux/browser_sign_in_start"
            ? { result: {} }
            : { error: { code: -32000, message: "refused", data: { reason: "browser.sign_in.refused" } } },
        ) as unknown as WebSocket,
    );
    await flow.start("person@example.com");
    await expect(flow.complete("000000")).rejects.toMatchObject({ reason: "browser.sign_in.refused" });
    expect(browserSignInNeeded()).toBe("device.identity_required");
    flow.close();
  });
});
