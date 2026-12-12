// l10n-allow-file: test fixture prompts and assertions, not shipped UI.
// Regression tests for the cold New Tab prompt-send race:
// 1. Cold `#nt-boot` / fast Enter submits must wait until acpmux installs `window.cmuxAcpmuxActions`
//    and connects `harnessSwitch`, never flushing right after `postNative("ready")`.
// 2. Client-only chat lifecycle calls (`chat.new`, `chat.send`, `chat.select`) must wait while the
//    page client is connecting or reconnecting (`pageClientLink`), never falling through to Swift's
//    unsupported `postNative`.
// 3. `#nt-boot`'s queued `pendingBootSubmit` must wait for host handshake (`startPending`) and, for
//    prompts with no cached harness yet, for the initial catalog instead of opening Harness Setup.
import { afterEach, beforeEach, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { prerenderNewTabHtml } from "../scripts/agent-pane/prerenderNewTab.mjs";
import { callNative } from "../src/agent-session/acpmux/callNative";
import { setNativeHost } from "../src/agent-session/acpmux/native";
import { initNewTabBoot } from "../src/agent-session/acpmux/newtab/boot";
import { NewTabScreen } from "../src/agent-session/acpmux/newtab/NewTabScreen";
import { newTabScreenActions } from "../src/agent-session/acpmux/newtab/screenActions";
import { EMPTY_OMNIBAR } from "../src/agent-session/acpmux/omnibar";
import { proseMirrorGlobals } from "../src/agent-session/acpmux/promptFieldTesting";
import { pageClientLink, paneSends, sendsHeldForHost } from "../src/agent-session/acpmux/sendWhenReady";
import { emptySnapshot } from "../src/agent-session/acpmux/snapshotCache";
import { noChat } from "../src/gallery/fixtures/acpmux";
import { settleReact } from "./support/domTeardown";

const ROOT = path.resolve(import.meta.dir, "..");

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "MutationObserver",
  "getSelection",
  "Element",
  "getComputedStyle",
  "ResizeObserver",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

beforeEach(() => {
  dom = new JSDOM(`<!doctype html><html><body>${prerenderNewTabHtml()}<main id="root"></main></body></html>`, {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const requestAnimationFrame = (callback: FrameRequestCallback) =>
    setTimeout(() => callback(Date.now()), 0) as unknown as number;
  for (const key of DOM_KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    ...proseMirrorGlobals(dom.window as unknown as Window & typeof globalThis),
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    requestAnimationFrame,
    cancelAnimationFrame: (handle: number) => clearTimeout(handle),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  Object.assign(dom.window, {
    ResizeObserver: scope.ResizeObserver,
    requestAnimationFrame,
    cancelAnimationFrame: scope.cancelAnimationFrame,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  paneSends.noAcpmux = false;
  pageClientLink.back();
});

afterEach(async () => {
  setNativeHost(undefined);
  pageClientLink.back();
  paneSends.noAcpmux = false;
  delete (dom?.window as unknown as { cmuxAcpmuxActions?: unknown } | undefined)?.cmuxAcpmuxActions;
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

function baseNewTabProps() {
  return {
    omnibar: EMPTY_OMNIBAR,
    onAsk: () => Promise.resolve(),
    onOpen: () => {},
    onSearch: () => {},
    onShell: () => {},
    onJump: () => {},
    onAction: () => {},
    onOpenSession: () => {},
    onShowAll: () => {},
  };
}

test("chat.new and chat.select wait for the page client instead of falling through to postNative", async () => {
  const hostCalls: string[] = [];
  setNativeHost(async (method) => {
    hostCalls.push(method);
    throw new Error(`unsupported host method: ${method}`);
  });
  const page = dom!.window as unknown as {
    cmuxAcpmuxActions?: Record<string, (params: Record<string, unknown>) => Promise<unknown>>;
  };
  delete page.cmuxAcpmuxActions;
  pageClientLink.lost();

  const clientCalls: Array<{ method: string; params: Record<string, unknown> }> = [];
  let newSettled = false;
  let selectSettled = false;

  const opened = callNative<string>("chat.new", { harness: "claude", cwd: "/tmp/proj" }).then((id) => {
    newSettled = true;
    return id;
  });
  const selected = callNative<string>("chat.select", { sessionId: "sess-1" }).then((id) => {
    selectSettled = true;
    return id;
  });

  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(hostCalls).toEqual([]);
  expect(newSettled).toBe(false);
  expect(selectSettled).toBe(false);
  expect(sendsHeldForHost.get()).toBe(true);

  page.cmuxAcpmuxActions = {
    "chat.new": async (params) => {
      clientCalls.push({ method: "chat.new", params });
      return "sess-new";
    },
    "chat.select": async (params) => {
      clientCalls.push({ method: "chat.select", params });
      return String(params.sessionId);
    },
  };
  pageClientLink.back();

  expect(await opened).toBe("sess-new");
  expect(await selected).toBe("sess-1");
  expect(hostCalls).toEqual([]);
  expect(sendsHeldForHost.get()).toBe(false);
  expect(clientCalls).toEqual([
    { method: "chat.new", params: { harness: "claude", cwd: "/tmp/proj" } },
    { method: "chat.select", params: { sessionId: "sess-1" } },
  ]);
});

test("newTabScreenActions.onAsk waits for the acpmux client when called while connecting", async () => {
  const hostCalls: string[] = [];
  setNativeHost(async (method) => {
    hostCalls.push(method);
    if (method === "chat.new" || method === "chat.send") {
      throw new Error(`cmux.protocol.unknown_op: ${method}`);
    }
    return undefined;
  });

  const page = dom!.window as unknown as {
    cmuxAcpmuxActions?: Record<string, (params: Record<string, unknown>) => Promise<unknown>>;
  };
  delete page.cmuxAcpmuxActions;
  pageClientLink.lost();

  const clientCalls: string[] = [];
  const actions = newTabScreenActions({
    callNative,
    cwd: "/Users/you",
    chatCwd: "/Users/you/proj",
    leave: () => {},
    selectSession: () => {},
    showAllChats: () => {},
    runShell: () => {},
  });

  const askPromise = actions.onAsk("claude", "fix the race", undefined, undefined);
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(hostCalls.filter((m) => m === "chat.new" || m === "chat.send")).toEqual([]);

  page.cmuxAcpmuxActions = {
    "chat.new": async () => {
      clientCalls.push("chat.new");
      return "sess-42";
    },
    "chat.send": async () => {
      clientCalls.push("chat.send");
      return undefined;
    },
  };
  pageClientLink.back();

  await askPromise;
  expect(clientCalls).toEqual(["chat.new", "chat.send"]);
  expect(hostCalls.filter((m) => m === "chat.new" || m === "chat.send")).toEqual([]);
});

test("cold #nt-boot Enter waits for handshake and initial catalog instead of opening setup or dropping prompt", async () => {
  const win = dom!.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  win.__cmuxNewTabContext = { template: "minimal" };
  dom!.window.document.hasFocus = () => true;

  const boot = initNewTabBoot(dom!.window.document, win)!;
  expect(boot).toBeDefined();
  boot.input.value = "ship the fix";
  boot.input.dispatchEvent(new dom!.window.Event("input"));
  boot.input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", cancelable: true }));
  expect(boot.pendingSubmit).toEqual({ cmd: false, alt: false });

  const asks: Array<{ harness: string; text: string; cwd?: string }> = [];
  const actions: string[] = [];
  const props = {
    ...baseNewTabProps(),
    onAsk: (harness: string, text: string, cwd?: string) => {
      asks.push({ harness, text, cwd });
      return Promise.resolve();
    },
    onAction: (id: string) => {
      actions.push(id);
    },
  };

  // Phase 1: Hydrated before handshake (`startPending: true`) and before acpmux catalog arrives.
  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={emptySnapshot()} startPending />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(asks).toEqual([]);
  expect(actions).toEqual([]);

  // Phase 2: Handshake delivered `startCwd`, but acpmux is still connecting with empty catalog.
  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={emptySnapshot()} startCwd="/Users/you/project" />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(asks).toEqual([]);
  expect(actions).toEqual([]);

  // Phase 3: acpmux connects and delivers its catalog.
  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={noChat()} startCwd="/Users/you/project" />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(actions).toEqual([]);
  // Unpicked folder passes `undefined` to `onAsk`; `screenActions` resolves it to `chatCwd` (`startCwd`).
  expect(asks).toEqual([{ harness: "claude", text: "ship the fix", cwd: undefined }]);
});

test("cold #nt-boot Enter with cached lastAgent still waits for startPending so handshake state settles", async () => {
  const win = dom!.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  win.__cmuxNewTabContext = { template: "minimal" };
  dom!.window.document.hasFocus = () => true;

  const boot = initNewTabBoot(dom!.window.document, win)!;
  boot.input.value = "check the logs";
  boot.input.dispatchEvent(new dom!.window.Event("input"));
  boot.input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", cancelable: true }));

  const asks: Array<{ harness: string; text: string }> = [];
  const props = {
    ...baseNewTabProps(),
    lastAgent: "claude",
    onAsk: (harness: string, text: string) => {
      asks.push({ harness, text });
      return Promise.resolve();
    },
  };

  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={emptySnapshot()} startPending />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(asks).toEqual([]);

  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={noChat()} />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(asks).toEqual([{ harness: "claude", text: "check the logs" }]);
});

test("cold #nt-boot URL Enter opens immediately without waiting for handshake or acpmux catalog", async () => {
  const win = dom!.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  win.__cmuxNewTabContext = { template: "minimal" };
  dom!.window.document.hasFocus = () => true;

  const boot = initNewTabBoot(dom!.window.document, win)!;
  boot.input.value = "https://example.com";
  boot.input.dispatchEvent(new dom!.window.Event("input"));
  boot.input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", cancelable: true }));

  const opened: string[] = [];
  const props = {
    ...baseNewTabProps(),
    onOpen: (url: string) => opened.push(url),
  };

  // Opening a URL goes to Swift directly and does not wait for `startPending` or acpmux catalog.
  await act(async () => {
    root!.render(<NewTabScreen {...props} snapshot={emptySnapshot()} startPending />);
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(opened).toEqual(["https://example.com"]);
});

test("paneSnapshot flushes pendingSubmits only after acpmux actions and harnessSwitch are wired", async () => {
  const sendWhenReady = (await import("../src/agent-session/acpmux/sendWhenReady")) as Record<string, unknown>;
  expect(typeof sendWhenReady.canSubmitToAcpmux).toBe("function");
  const canSubmit = sendWhenReady.canSubmitToAcpmux as (
    handshaken: boolean,
    page?: { cmuxAcpmuxActions?: Record<string, unknown> },
  ) => boolean;

  expect(canSubmit(false, {})).toBe(false);
  expect(canSubmit(true, {})).toBe(false);
  expect(
    canSubmit(true, {
      cmuxAcpmuxActions: { "chat.new": () => {}, "chat.send": () => {}, "chat.select": () => {} },
    }),
  ).toBe(true);
  paneSends.noAcpmux = true;
  expect(canSubmit(true, {})).toBe(true);
  paneSends.noAcpmux = false;

  const paneSnapshotSource = fs.readFileSync(path.join(ROOT, "src/agent-session/acpmux/pane/paneSnapshot.ts"), "utf8");
  const connectIdx = paneSnapshotSource.indexOf("await AcpmuxDirectClient.connect(");
  const switchConnectIdx = paneSnapshotSource.indexOf("harnessSwitch.connect(switchPort);");
  const snapshotIdx = paneSnapshotSource.indexOf("client.snapshot();");
  const pageBackIdx = paneSnapshotSource.indexOf("pageClientLink.back();", switchConnectIdx);
  const flushIdx = paneSnapshotSource.indexOf("pendingSubmits.current.splice(0)", switchConnectIdx);
  const earlyFlushIdx = paneSnapshotSource.indexOf(
    "pendingSubmits.current.splice(0)",
    paneSnapshotSource.indexOf("handshakenRef.current = true;"),
  );

  expect(connectIdx).toBeGreaterThan(0);
  expect(switchConnectIdx).toBeGreaterThan(connectIdx);
  expect(snapshotIdx).toBeGreaterThan(switchConnectIdx);
  expect(pageBackIdx).toBeGreaterThan(snapshotIdx);
  expect(flushIdx).toBeGreaterThan(snapshotIdx);
  // The only pre-connect flush allowed is inside the `paneSends.noAcpmux = true` branch.
  const noAcpmuxIdx = paneSnapshotSource.indexOf("paneSends.noAcpmux = true;");
  expect(earlyFlushIdx).toBeGreaterThan(noAcpmuxIdx);
});
