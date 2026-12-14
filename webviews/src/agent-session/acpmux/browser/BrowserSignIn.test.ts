import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { BrowserSignInGate } from "./BrowserSignIn";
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
const globals = {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  KeyboardEvent: dom.window.KeyboardEvent,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
};
const saved = new Map<string, unknown>();
beforeAll(() => {
  for (const key of Object.keys(globals)) saved.set(key, scope[key]);
  Object.assign(scope, globals);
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
  for (const [key, value] of saved)
    if (value === undefined) delete scope[key];
    else scope[key] = value;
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

  test("a consumed code returns to the same email and retries with a fresh attempt", async () => {
    signOutBrowserDevice();
    const sockets: FakeSocket[] = [];
    const savedSocket = scope.WebSocket;
    const savedAct = scope.IS_REACT_ACT_ENVIRONMENT;
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    scope.WebSocket = class extends FakeSocket {
      constructor(url: string, protocols: string[]) {
        let pending = false;
        super(url, protocols, (method, params) => {
          if (method === "_acpmux/browser_sign_in_start") {
            pending = true;
            return { result: {} };
          }
          const reason = pending ? "browser.sign_in.refused" : "browser.sign_in.not_started";
          const accepted = pending && params.code === "123456";
          pending = false;
          return accepted ? { result: { accessToken: "access", publicKey: "AAAA" } } : { error: { data: { reason } } };
        });
        sockets.push(this);
      }
    };
    const host = dom.window.document.createElement("main");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    const field = () => host.querySelector("input")!;
    const type = (value: string) =>
      act(async () => {
        Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!.call(field(), value);
        field().dispatchEvent(new dom.window.Event("input", { bubbles: true }));
      });
    const submit = () =>
      act(async () => {
        host.querySelector("form")!.dispatchEvent(new dom.window.Event("submit", { bubbles: true, cancelable: true }));
      });
    try {
      await act(async () => root.render(createElement(BrowserSignInGate)));
      await type("person@example.com");
      await submit();
      expect(field().autocomplete).toBe("one-time-code");
      await type("000000");
      await submit();
      expect(sockets[0]?.closed).toBe(true);
      expect(host.querySelector('[role="alert"]')).not.toBeNull();
      expect(field().type).toBe("email");
      expect(field().value).toBe("person@example.com");

      await submit();
      expect(host.querySelector('[role="alert"]')).toBeNull();
      expect(field().value).toBe("");
      await type("123456");
      await submit();
      expect(sockets).toHaveLength(2);
      expect(sockets[1]?.sent[0]?.params.email).toBe("person@example.com");
      expect(host.querySelector("form")).toBeNull();
    } finally {
      act(() => root.unmount());
      host.remove();
      scope.WebSocket = savedSocket;
      if (savedAct === undefined) delete scope.IS_REACT_ACT_ENVIRONMENT;
      else scope.IS_REACT_ACT_ENVIRONMENT = savedAct;
    }
  });
});
