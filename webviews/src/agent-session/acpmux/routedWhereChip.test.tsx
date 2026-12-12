// A new chat in a Remote Space whose computer is an SSH host: the page's own acpmux is the host's (the app's wire to it,
// route origin `remote`), and the composer's Where chip read "This Mac" (rs-int-18 run 3, the chat that waited for
// Trust folder). The page's `local` row is the route's machine there: Where names it, never This Mac. A page of this
// Mac still reads This Mac.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerContext } from "./ComposerContext";
import type { ChatPlace } from "./chatMachine";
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

async function teardown(): Promise<void> {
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
}

afterEach(teardown);

async function computerChip(route: ChatPlace | undefined, machine: string | undefined = "cmuxnp-dev-sshtest"): Promise<string> {
  await teardown();
  const container = installDom();
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <ComposerContext
        summary={{ sessionId: "", harness: "claude", turnCount: 0, ...(machine ? { machine } : {}) }}
        sessions={[]}
        environments
        localName="Lab Mac"
        onProject={() => {}}
        onNoProject={() => {}}
        {...(route ? { route } : {})}
      />,
    );
  });
  const chips = [...container.querySelectorAll<HTMLElement>("[aria-label]")]
    .map((node) => node.getAttribute("aria-label") ?? "")
    .filter((label) => label.startsWith("Computer: "));
  return chips.join(" | ") + " || " + (container.textContent ?? "");
}

test("a new chat whose page reaches an SSH host never says This Mac", async () => {
  const shown = await computerChip({ origin: "remote" });
  expect(shown).not.toContain("This Mac");
  expect(shown).toContain("cmuxnp-dev-sshtest");
});

test("the Where chip's visible face names the host, not Choose machine", async () => {
  const shown = await computerChip({ origin: "remote" });
  const face = shown.split(" || ")[1] ?? "";
  expect(face).toContain("cmuxnp-dev-sshtest");
  expect(face).not.toContain("Choose machine");
});

test("a routed page with no machine name says neither This Mac nor this Mac's name", async () => {
  const shown = await computerChip({ origin: "remote" }, undefined);
  expect(shown).not.toContain("This Mac");
  expect(shown).not.toContain("Lab Mac");
});

test("a new chat on a page of this Mac still says This Mac", async () => {
  expect(await computerChip(undefined)).toContain("This Mac");
});
