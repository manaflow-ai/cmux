// cmux#65995, as the pane runs it: a chat whose last turn failed signed out, then a held pick of
// another harness's model (forkHold.ts). The composer's sign-in answer, which gates Send, moves to the
// picked harness the moment the pick is held and back to the chat when it is dropped.
import { afterEach, expect, test } from "bun:test";
import { settleReact } from "../../../test/support/domTeardown";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { ReadSessionAuth } from "./sessionAuth";
import { importWithDom } from "../../../test/support/importWithDom";

const { clearHeldFork, holdFork, useHeldFork } = await importWithDom(() => import("./forkHold"));
const { authBlocksSend, composerAuthQuery, isAuthPreflightPending, useRouteAuthSwitch, useSessionAuth } =
  await importWithDom(() => import("./sessionAuth"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, key in scope ? scope[key] : undefined);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  clearHeldFork("chat-1");
  act(() => root?.unmount());
  await settleReact();
  root = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

// fixed-wait: the read is scheduled by afterNextPaint's timer and answers on a promise; no DOM or
// event marks it, so the test waits past that timer as the page would.
const settle = () => act(() => new Promise((resolve) => setTimeout(resolve, 5)));

test("a held pick of a signed-in harness unblocks Send in a chat whose last turn failed signed out", async () => {
  const asked: unknown[] = [];
  const read: ReadSessionAuth = async (query) => {
    asked.push(query);
    if ("sessionId" in query) return { state: "signedOut", source: "turn", evidenceAt: 1, harness: "claude" };
    return { state: "ready", source: "authCheck", evidenceAt: 2, harness: query.target.harness };
  };
  const blocked: boolean[] = [];
  function Pane() {
    const held = useHeldFork("chat-1");
    const query = composerAuthQuery({
      sessionId: "chat-1",
      harness: "claude",
      ...(held ? { next: held.harness } : {}),
      cwd: "/repo",
      local: true,
    });
    const { auth, pending } = useSessionAuth(query, read);
    if (!pending) blocked.push(authBlocksSend(auth));
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Pane />));
  await settle();
  expect(blocked.at(-1)).toBe(true);

  await act(async () => holdFork({ sessionId: "chat-1", harness: "codex", model: "gpt-5.5" }));
  await settle();
  expect(asked.at(-1)).toEqual({ target: { harness: "codex", cwd: "/repo" } });
  expect(blocked.at(-1)).toBe(false);

  // A pick of the chat's own harness again drops the held pick: Send waits on the chat once more.
  await act(async () => clearHeldFork("chat-1"));
  await settle();
  expect(blocked.at(-1)).toBe(true);
});

test("useRouteAuthSwitch tracks and settles on the forked session id after an account-switch fork", async () => {
  let epochs = 0;
  let api: ReturnType<typeof useRouteAuthSwitch> | undefined;
  function Harness() {
    api = useRouteAuthSwitch(
      async (sessionId) => (sessionId === "chat-1" ? "fork-agy-b" : undefined),
      () => {
        epochs += 1;
      },
    );
    return null;
  }
  root = createRoot(installDom());
  await act(async () => root!.render(<Harness />));
  await act(async () => {
    await api!.switchRoute("chat-1", "antigravity-login");
  });
  expect(epochs).toBe(1);
  expect(api!.routeChanging).toBe("fork-agy-b");
  expect(api!.routeAuthPending).toBe(true);
  expect(isAuthPreflightPending(api!.routeChanging, api!.routeAuthPending, "chat-1", false)).toBe(false);
  expect(isAuthPreflightPending(api!.routeChanging, api!.routeAuthPending, "fork-agy-b", false)).toBe(true);

  await act(async () => {
    api!.settleRoute("fork-agy-b", false);
  });
  expect(api!.routeChanging).toBeUndefined();
  expect(api!.routeAuthPending).toBe(false);
});
