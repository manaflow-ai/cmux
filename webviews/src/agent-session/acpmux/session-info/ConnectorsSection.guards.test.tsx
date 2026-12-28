// l10n-allow-file: test fixture MCP server names, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ReconnectButton } from "./ConnectorsSection";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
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

test("ReconnectButton deduplicates same-tick clicks and recovers if reconnect throws synchronously", async () => {
  const calls: string[] = [];
  let resolveFirst!: () => void;
  const reconnect = (server: string) => {
    calls.push(server);
    if (calls.length === 1) {
      return new Promise<void>((resolve) => {
        resolveFirst = resolve;
      });
    }
    throw new Error("bridge offline");
  };

  act(() => root!.render(<ReconnectButton name="linear" reconnect={reconnect} />));
  const btn = container.querySelector<HTMLButtonElement>("button")!;

  // Same-tick double click fires only one reconnect request.
  await act(async () => {
    btn.click();
    btn.click();
  });
  expect(calls).toEqual(["linear"]);
  expect(btn.disabled).toBe(true);
  expect(btn.getAttribute("data-state")).toBe("reconnecting");

  await act(async () => {
    resolveFirst();
    await Promise.resolve();
  });
  expect(btn.disabled).toBe(false);
  expect(btn.getAttribute("data-state")).toBe("idle");

  // Synchronous throw must transition to failed instead of staying stuck disabled in reconnecting.
  await act(async () => {
    btn.click();
    await Promise.resolve();
  });
  expect(calls).toEqual(["linear", "linear"]);
  expect(btn.disabled).toBe(false);
  expect(btn.getAttribute("data-state")).toBe("failed");
});

test("ReconnectButton resets state and drops stale completions when server name changes", async () => {
  let rejectLinear!: (err: Error) => void;
  const reconnect = (server: string) => {
    if (server === "linear") {
      return new Promise<void>((_, reject) => {
        rejectLinear = reject;
      });
    }
    return Promise.resolve();
  };

  act(() => root!.render(<ReconnectButton name="linear" reconnect={reconnect} />));
  const btn = container.querySelector<HTMLButtonElement>("button")!;
  await act(async () => {
    btn.click();
  });
  expect(btn.getAttribute("data-state")).toBe("reconnecting");

  // Switching server resets state to idle and allows reconnecting the new server immediately.
  act(() => root!.render(<ReconnectButton name="github" reconnect={reconnect} />));
  expect(btn.disabled).toBe(false);
  expect(btn.getAttribute("data-state")).toBe("idle");

  // Late rejection from the previous server must not mark the new server as failed.
  await act(async () => {
    rejectLinear(new Error("stale"));
    await Promise.resolve();
  });
  expect(btn.getAttribute("data-state")).toBe("idle");
});
