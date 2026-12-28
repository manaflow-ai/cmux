// l10n-allow-file: test fixture error text, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import type { ChangesSource } from "../agent-session/acpmux/changes/model";
import { PullRequestActionButton, PullRequestActionStatus, usePullRequestAction } from "./PullRequestAction";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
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

function Harness({ source }: { source: ChangesSource }) {
  const action = usePullRequestAction(source);
  return (
    <>
      <PullRequestActionButton action={action} />
      <PullRequestActionStatus action={action} />
    </>
  );
}

test("usePullRequestAction recovers from synchronous throws instead of staying permanently busy", async () => {
  let attempts = 0;
  const source = {
    pullRequest: () => {
      attempts += 1;
      if (attempts === 1) throw new Error("git bridge offline");
      return Promise.resolve();
    },
  } as unknown as ChangesSource;

  act(() => root!.render(<Harness source={source} />));
  const btn = () => container.querySelector<HTMLButtonElement>('button[data-tool="pull-request"]')!;

  await act(async () => {
    btn().click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(attempts).toBe(1);
  expect(btn().disabled).toBe(false);
  expect(container.querySelector('[role="alert"]')?.textContent).toBe("git bridge offline");

  // Retry works cleanly once recovered.
  await act(async () => {
    btn().click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(attempts).toBe(2);
  expect(btn().disabled).toBe(false);
  expect(container.querySelector('[role="alert"]')).toBeNull();
});
