// Cloud picked in a chat whose pane is routed to another of the person's machines (an SSH machine, a Cloud
// machine the app does not mark as their own): the folder menu read "No recent folders" with every folder of
// that machine gone. The menu dropped the route's folders on any Cloud pick, and no Cloud row lists them.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ComposerContext } from "./ComposerContext";
import type { ChatPlace } from "./chatMachine";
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

const CLOUD: RunModeRows = { mode: "cloud", onMode: () => {} };
const MACHINE_FOLDERS = [
  { cwd: "/home/me/api", label: "api" },
  { cwd: "/home/me/web", label: "web" },
];

async function menuRows(route: ChatPlace | undefined, runMode: RunModeRows): Promise<string[]> {
  await teardown();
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
        projectChoices={MACHINE_FOLDERS}
        machineFolders={MACHINE_FOLDERS}
        {...(route ? { route } : {})}
        runMode={runMode}
      />,
    );
  });
  await act(async () => container.querySelector<HTMLButtonElement>('[aria-label="Folder"]')!.click());
  await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
  return [...document.querySelectorAll<HTMLElement>(".acpmux-folder-popover .ui-combobox-scroll [role=option]")].map(
    (row) => row.querySelector(".acpmux-menu-label")?.textContent ?? "",
  );
}

for (const origin of ["remote", "peer"] as const)
  test(`Cloud picked over a ${origin} route keeps that machine's folders in the menu`, async () => {
    expect(await menuRows({ origin }, CLOUD)).toEqual(expect.arrayContaining(["api", "web"]));
    expect(document.querySelector(".acpmux-location-empty")).toBeNull();
  });

test("Cloud picked over a route to the person's own Cloud machine lists its folders", async () => {
  expect(await menuRows({ origin: "remote", ownerCloud: true }, CLOUD)).toEqual(expect.arrayContaining(["api", "web"]));
  expect(document.querySelector(".acpmux-location-empty")).toBeNull();
});

test("Cloud picked on a page of this Mac still lists this Mac's folders", async () => {
  expect(await menuRows(undefined, CLOUD)).toEqual(expect.arrayContaining(["api", "web"]));
});
