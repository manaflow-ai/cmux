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
    if (op === "state") {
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

test("ShareDialogHost refreshes reopened dialog when a pending change finishes on the same chat, but drops updates after switching chats", async () => {
  const container = installDom();
  let inviteResolved = false;
  let resolveInvite!: () => void;
  let stateCalls = 0;

  const call: ShareCall = (op) => {
    if (op === "state") {
      stateCalls += 1;
      return Promise.resolve({
        shares: inviteResolved
          ? [
              {
                shareId: "lnk-2",
                state: "active",
                url: null,
                inviteUrl: "https://example.com/i/2",
                role: null,
                createdAt: 1,
                expiresAt: 0,
                usesLeft: 0,
                guests: [],
                invitees: [{ account: "@alex", role: "view", state: "invited", joined: false }],
              },
            ]
          : [],
      });
    }
    if (op === "invite") {
      return new Promise((resolve) => {
        resolveInvite = () => {
          inviteResolved = true;
          resolve({});
        };
      });
    }
    return Promise.resolve({});
  };

  await act(async () => {
    root = createRoot(container);
    root.render(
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
  expect(stateCalls).toBe(1);

  const input = dom!.window.document.querySelector<HTMLInputElement>(".share-dialog__field")!;
  const form = dom!.window.document.querySelector<HTMLFormElement>("form.share-dialog__add")!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "@alex");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });

  // Close and reopen while the invite is still pending: reopen reads the pre-invite empty list.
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
  expect(stateCalls).toBe(2);
  expect(dom!.window.document.body.textContent ?? "").not.toContain("@alex");

  // Pending invite finishes while reopened on the same chat: dialog refreshes and displays @alex.
  await act(async () => {
    resolveInvite();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(stateCalls).toBe(3);
  expect(dom!.window.document.body.textContent ?? "").toContain("@alex");

  // Start another pending invite, switch to a different sessionId, then resolve: must not reload old client.
  inviteResolved = false;
  const input2 = dom!.window.document.querySelector<HTMLInputElement>(".share-dialog__field")!;
  const form2 = dom!.window.document.querySelector<HTMLFormElement>("form.share-dialog__add")!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input2), "value")!.set!.call(input2, "@sam");
    input2.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    form2.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await act(async () => {
    root!.render(
      <ShareDialogHost
        sessionId="sess-2"
        chat="Other chat"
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
  const statesAfterSwitch = stateCalls;
  await act(async () => {
    resolveInvite();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(stateCalls).toBe(statesAfterSwitch);
});
