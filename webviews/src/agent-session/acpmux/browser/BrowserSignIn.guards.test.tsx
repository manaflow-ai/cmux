// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { BrowserSignInGate } from "./BrowserSignIn";
import { clearBrowserDeviceIdentity, noteBrowserChatRefusal, setBrowserSignInLink } from "../browserDevice";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

class DeferredSocket {
  static instances: DeferredSocket[] = [];
  sent: { id: number; method: string; params: Record<string, unknown> }[] = [];
  onopen: (() => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;
  onmessage: ((message: { data: unknown }) => void) | null = null;
  closed = false;
  constructor() {
    DeferredSocket.instances.push(this);
    queueMicrotask(() => this.onopen?.());
  }
  send(text: string) {
    this.sent.push(JSON.parse(text));
  }
  reply(result: Record<string, unknown>) {
    const req = this.sent.at(-1);
    if (!req) return;
    this.onmessage?.({ data: JSON.stringify({ jsonrpc: "2.0", id: req.id, result }) });
  }
  close() {
    this.closed = true;
  }
}

function installDom(): HTMLElement {
  DeferredSocket.instances = [];
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "https://hub.example/app/",
    pretendToBeVisual: true,
  });
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    WebSocket: DeferredSocket,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  dom.window.document.documentElement.dataset.cmuxBrowserPane = "";
  setBrowserSignInLink({ endpoint: "wss://hub.example/ws", token: "tok" });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  setBrowserSignInLink(undefined);
  clearBrowserDeviceIdentity();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("BrowserSignInGate deduplicates same-tick submits and closes flow cleanly on unmount", async () => {
  const container = installDom();
  noteBrowserChatRefusal("device.identity_required");

  await act(async () => {
    root = createRoot(container);
    root.render(<BrowserSignInGate />);
  });

  const input = container.querySelector<HTMLInputElement>("input[type='email']")!;
  const form = input.closest("form")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, "dev@example.com");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // Same-tick double submit opens only one sign-in flow socket.
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    await Promise.resolve();
  });
  expect(DeferredSocket.instances).toHaveLength(1);
  const socket = DeferredSocket.instances[0]!;
  expect(socket.sent.map((r) => r.method)).toEqual(["_acpmux/browser_sign_in_start"]);

  // Unmount while start is pending: socket closes and late reply does not throw or update state.
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  expect(socket.closed).toBe(true);
  await act(async () => {
    socket.reply({ ok: true });
    await Promise.resolve();
  });
});
