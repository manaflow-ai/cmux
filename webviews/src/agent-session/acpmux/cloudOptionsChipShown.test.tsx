// https://github.com/manaflow-ai/cmux/issues/76080 (Austin): the Cloud options (sliders) button was missing next to
// the Cloud picker some of the time. It showed only once the app's account read said signed in, and that verdict is
// unknown until the machine list answers, and again after a team change or a refused read. It now shows whenever
// Cloud is picked for a new chat.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerContext } from "./ComposerContext";
import type { RunModeRows } from "./sandboxRun";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
    "IS_REACT_ACT_ENVIRONMENT",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "getComputedStyle",
    "MutationObserver",
    "ResizeObserver",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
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

const rows = (mode: RunModeRows["mode"]): RunModeRows => ({
  mode,
  onMode: () => {},
  cloudOptions: { value: {}, onChange: () => {} },
});

async function render(runMode: RunModeRows, signedIn: boolean | undefined): Promise<HTMLElement | null> {
  const container = installDom();
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <ComposerContext
        summary={{ sessionId: "", harness: "claude", turnCount: 0 }}
        sessions={[]}
        environments
        onProject={() => {}}
        onNoProject={() => {}}
        projectChoices={[{ cwd: "/Users/me/cmuxterm-hq", label: "cmuxterm-hq" }]}
        runMode={runMode}
        {...(signedIn === undefined ? {} : { cloudSignedIn: signedIn })}
      />,
    );
  });
  return container.querySelector("button[data-menu='cloudOptions']");
}

for (const signedIn of [undefined, true, false])
  test(`Cloud picked shows the Cloud options button whatever the account read says (${String(signedIn)})`, async () => {
    expect(await render(rows("cloud"), signedIn)).not.toBeNull();
  });

test("This Mac picked shows no Cloud options button", async () => {
  expect(await render(rows("persistent"), true)).toBeNull();
});
