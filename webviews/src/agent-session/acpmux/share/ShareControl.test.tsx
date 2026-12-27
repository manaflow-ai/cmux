import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ShareDialogHost } from "./ShareControl";
import type { ShareCall, ShareView } from "./shareState";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const pendingRafs = new Set<ReturnType<typeof setTimeout>>();

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "SVGElement",
    "Element",
    "Document",
    "ShadowRoot",
    "MouseEvent",
    "KeyboardEvent",
    "getComputedStyle",
    "ResizeObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  const raf = (fn: FrameRequestCallback) => {
    const id = setTimeout(() => {
      pendingRafs.delete(id);
      fn(Date.now());
    }, 0);
    pendingRafs.add(id);
    return id as unknown as number;
  };
  const caf = (id: number) => {
    const handle = id as unknown as ReturnType<typeof setTimeout>;
    pendingRafs.delete(handle);
    clearTimeout(handle);
  };
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Element: win.Element,
    Document: win.Document,
    ShadowRoot: win.ShadowRoot,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    ResizeObserver: StubResizeObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  for (const id of pendingRafs) clearTimeout(id);
  pendingRafs.clear();
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  for (const id of pendingRafs) clearTimeout(id);
  pendingRafs.clear();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const INITIAL_VIEW: ShareView = {
  people: [{ account: "@sam", role: "view", joined: false }],
  general: "restricted",
  links: [],
  inviteUrl: "https://share.example.com/i/1",
  guestsNow: 0,
  requests: [],
};

test("ShareDialogHost deduplicates same-tick submits, recovers from sync throws, and drops late replies after close", async () => {
  const container = installDom();
  let listCalls = 0;
  let inviteCalls = 0;
  let throwInvite = true;
  let resolveInvite!: () => void;

  const call: ShareCall = (op) => {
    if (op === "list") {
      listCalls += 1;
      return Promise.resolve({ shares: [] });
    }
    if (op === "invite") {
      inviteCalls += 1;
      if (throwInvite) {
        throwInvite = false;
        throw new Error("sync invite fail");
      }
      return new Promise<unknown>((resolve) => {
        resolveInvite = () => resolve({});
      });
    }
    return Promise.resolve({});
  };

  root = createRoot(container);
  await act(async () => {
    root!.render(
      <ShareDialogHost
        sessionId="sess-1"
        chat="Design chat"
        open={true}
        onOpenChange={() => undefined}
        call={call}
        initial={INITIAL_VIEW}
      />,
    );
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

  const input = dom!.window.document.querySelector<HTMLInputElement>(".share-dialog__field")!;
  const form = dom!.window.document.querySelector<HTMLFormElement>("form.share-dialog__add")!;
  const inviteBtn = () => form.querySelector<HTMLButtonElement>('button[type="submit"]')!;
  expect(input).not.toBeNull();

  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "@alex");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // First submit throws synchronously: busy must recover cleanly and show failure status.
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await act(async () => {});
  expect(inviteCalls).toBe(1);
  expect(dom!.window.document.querySelector(".share-dialog__status")?.getAttribute("role")).toBe("alert");

  // Type again and submit twice in the same tick: only one invite call fires.
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "@alex");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  expect(inviteBtn().disabled).toBe(false);
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  expect(inviteCalls).toBe(2);
  expect(inviteBtn().disabled).toBe(true);

  // Close the dialog before the invite resolves: late settlement must not trigger reload (list).
  const listsBeforeClose = listCalls;
  await act(async () => {
    root!.render(
      <ShareDialogHost
        sessionId="sess-1"
        chat="Design chat"
        open={false}
        onOpenChange={() => undefined}
        call={call}
        initial={INITIAL_VIEW}
      />,
    );
  });
  await act(async () => {
    resolveInvite();
    await Promise.resolve();
  });
  expect(listCalls).toBe(listsBeforeClose);
});
