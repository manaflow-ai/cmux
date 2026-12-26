import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { StopButton } from "./SubagentGroup";
import type { Subagent } from "./subagentFold";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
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
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const agent = (id: string, name: string): Subagent => ({
  id,
  parent: null,
  name,
  state: "running",
  startedAt: 1_000,
});

test("StopButton scopes stopping/failed state to agent.id and ignores late rejections from prior agents", async () => {
  const container = installDom();
  root = createRoot(container);
  let rejectA!: (reason: unknown) => void;
  const stopA = () =>
    new Promise<void>((_, reject) => {
      rejectA = reject;
    });
  await act(async () => root!.render(<StopButton agent={agent("a", "Builder A")} stop={stopA} />));
  const button = () => container.querySelector<HTMLButtonElement>(".cv-subagent__stop")!;
  expect(button().dataset.state).toBe("idle");
  expect(button().disabled).toBe(false);

  await act(async () => button().click());
  expect(button().dataset.state).toBe("stopping");
  expect(button().disabled).toBe(true);

  // Re-render for a different subagent: must start idle and enabled.
  await act(async () => root!.render(<StopButton agent={agent("b", "Builder B")} stop={async () => {}} />));
  expect(button().dataset.state).toBe("idle");
  expect(button().disabled).toBe(false);

  // Late rejection from agent A must not mark agent B as failed.
  await act(async () => {
    rejectA(new Error("failed"));
    await Promise.resolve();
  });
  expect(button().dataset.state).toBe("idle");
  expect(button().disabled).toBe(false);
});

test("StopButton recovers to failed instead of stranding disabled if stop() throws synchronously", async () => {
  const container = installDom();
  root = createRoot(container);
  const throwingStop = (): Promise<unknown> => {
    throw new Error("sync failure");
  };
  await act(async () => root!.render(<StopButton agent={agent("a", "Builder A")} stop={throwingStop} />));
  const button = () => container.querySelector<HTMLButtonElement>(".cv-subagent__stop")!;
  await act(async () => {
    button().click();
    await Promise.resolve();
  });
  expect(button().dataset.state).toBe("failed");
  expect(button().disabled).toBe(false);
});
