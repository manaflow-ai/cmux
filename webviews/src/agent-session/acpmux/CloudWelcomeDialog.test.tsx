// First-time Welcome to cmux NEXT Cloud dialog component tests (CloudWelcomeDialog.tsx).
import { afterEach, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { memoryTipHost } from "../../ui/featureTips/store";
import { CloudWelcomeDialog } from "./CloudWelcomeDialog";
import { CLOUD_WELCOME_ID, useCloudWelcome } from "./cloudWelcome";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

afterEach(async () => {
  act(() => root?.unmount());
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

function installDom(): Document {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  for (const key of KEYS) if (!saved.has(key)) saved.set(key, scope[key]);
  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document;
}

async function renderDialog(handlers: {
  onDismiss: () => void;
  onOpenSettings: (section: "cloud" | "projects") => void;
}) {
  const doc = installDom();
  root = createRoot(doc.getElementById("root")!);
  await act(async () => {
    root!.render(<CloudWelcomeDialog open onDismiss={handlers.onDismiss} onOpenSettings={handlers.onOpenSettings} />);
  });
  await settleReact();
  return {
    doc,
    byId: (id: string) => doc.querySelector(`[data-testid="${id}"]`) as HTMLButtonElement,
  };
}

test("renders title, description, GitHub & Environments rows, and focuses Open Cloud Settings", async () => {
  const { doc, byId } = await renderDialog({
    onDismiss: () => undefined,
    onOpenSettings: () => undefined,
  });
  const text = doc.body.textContent ?? "";
  expect(text).toContain("Welcome to cmux NEXT Cloud");
  expect(text).toContain("isolated machines");
  expect(text).toContain("GitHub");
  expect(text).toContain("cmux GitHub App");
  expect(text).toContain("Environments");
  expect(text).toContain("setup scripts");
  expect(text).toContain("Not now");
  expect(text).toContain("Open Cloud Settings");

  expect(doc.querySelector('[role="dialog"]')).not.toBeNull();
  expect(byId("cloud-welcome-not-now").getAttribute("aria-keyshortcuts")).toBe("Escape");
  expect(byId("cloud-welcome-open-settings").getAttribute("aria-keyshortcuts")).toBe("Enter");
  expect(doc.activeElement?.getAttribute("data-testid")).toBe("cloud-welcome-open-settings");
});

test("Escape dismisses and Return activates Open Cloud Settings", async () => {
  let dismissed = 0;
  const opened: string[] = [];
  const { doc } = await renderDialog({
    onDismiss: () => {
      dismissed += 1;
    },
    onOpenSettings: (section) => opened.push(section),
  });

  // Pressing Enter on the dialog popup (outside any button) triggers Open Cloud Settings.
  const dialog = doc.querySelector('[role="dialog"]') as HTMLElement;
  await act(async () => {
    dialog.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  expect(opened).toEqual(["cloud"]);
  expect(dismissed).toBe(0);

  // Pressing Escape dismisses the dialog.
  await act(async () => {
    dialog.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(dismissed).toBe(1);
});

test("clicking the backdrop dismisses and records closed", async () => {
  const doc = installDom();
  const host = memoryTipHost();
  let triggerCloud!: () => void;

  function Harness() {
    const welcome = useCloudWelcome({
      host,
      readStatus: async () => ({ state: "not_connected", reposScope: null, githubAuthMode: "unset" }),
      isKey: () => true,
    });
    triggerCloud = welcome.onCloudSelected;
    return welcome.open ? (
      <CloudWelcomeDialog onDismiss={welcome.dismiss} onOpenSettings={welcome.openSettings} />
    ) : null;
  }

  root = createRoot(doc.getElementById("root")!);
  await act(async () => root!.render(<Harness />));
  await act(async () => triggerCloud());
  await settleReact();

  const backdrop = doc.querySelector(".ui-backdrop") as HTMLElement | null;
  expect(backdrop).not.toBeNull();
  await act(async () => {
    backdrop!.dispatchEvent(new dom!.window.MouseEvent("pointerdown", { bubbles: true }));
    backdrop!.click();
  });
  await settleReact();
  expect(doc.querySelector('[role="dialog"]')).toBeNull();
  expect(host.records[CLOUD_WELCOME_ID]).toBe("closed");
});

test("clicking GitHub, Environments, Open Cloud Settings, and Not now persists and opens Settings", async () => {
  const runCase = async (
    testId: string,
    callSucceeds: boolean,
  ): Promise<{
    record: string | undefined;
    actions: Array<{ method: string; params: Record<string, unknown> }>;
    links: string[];
    stillOpen: boolean;
  }> => {
    const doc = installDom();
    const host = memoryTipHost();
    const actions: Array<{ method: string; params: Record<string, unknown> }> = [];
    const links: string[] = [];
    let triggerCloud!: () => void;

    function Harness() {
      const welcome = useCloudWelcome({
        host,
        readStatus: async () => ({ state: "not_connected", reposScope: null, githubAuthMode: "unset" }),
        isKey: () => true,
        call: async (method, params) => {
          actions.push({ method, params });
          if (!callSucceeds) throw new Error("native unavailable");
          return {};
        },
        openLink: (href) => links.push(href),
      });
      triggerCloud = welcome.onCloudSelected;
      return welcome.open ? (
        <CloudWelcomeDialog onDismiss={welcome.dismiss} onOpenSettings={welcome.openSettings} />
      ) : null;
    }

    root = createRoot(doc.getElementById("root")!);
    await act(async () => root!.render(<Harness />));
    await act(async () => triggerCloud());
    await settleReact();

    const button = doc.querySelector(`[data-testid="${testId}"]`) as HTMLButtonElement;
    expect(button).not.toBeNull();
    await act(async () => button.click());
    await settleReact();

    const stillOpen = doc.querySelector('[role="dialog"]') !== null;
    act(() => root?.unmount());
    root = undefined;
    await settleReact();
    dom?.window.close();
    dom = undefined;
    return { record: host.records[CLOUD_WELCOME_ID], actions, links, stillOpen };
  };

  // GitHub row -> Settings -> Cloud + "used"
  const github = await runCase("cloud-welcome-github", true);
  expect(github).toEqual({
    record: "used",
    actions: [{ method: "action.run", params: { id: "openSettings", section: "cloud" } }],
    links: [],
    stillOpen: false,
  });

  // Open Cloud Settings -> Settings -> Cloud (with cmux://settings/cloud fallback when action.run rejects) + "used"
  const primaryFallback = await runCase("cloud-welcome-open-settings", false);
  expect(primaryFallback).toEqual({
    record: "used",
    actions: [{ method: "action.run", params: { id: "openSettings", section: "cloud" } }],
    links: ["cmux://settings/cloud"],
    stillOpen: false,
  });

  // Environments row -> Settings -> Projects & Setup + "used"
  const env = await runCase("cloud-welcome-environments", true);
  expect(env).toEqual({
    record: "used",
    actions: [{ method: "action.run", params: { id: "openSettings", section: "projects" } }],
    links: [],
    stillOpen: false,
  });

  // Environments row fallback -> cmux://settings/projects + "used"
  const envFallback = await runCase("cloud-welcome-environments", false);
  expect(envFallback).toEqual({
    record: "used",
    actions: [{ method: "action.run", params: { id: "openSettings", section: "projects" } }],
    links: ["cmux://settings/projects"],
    stillOpen: false,
  });

  // Not now -> closes + "closed" + no Settings call
  const notNow = await runCase("cloud-welcome-not-now", true);
  expect(notNow).toEqual({
    record: "closed",
    actions: [],
    links: [],
    stillOpen: false,
  });
});

test("centers the glass dialog without transform so sheet scale animation stays centered", () => {
  const css = readFileSync(new URL("./cloudWelcome.css", import.meta.url), "utf8");
  const rule = css.slice(css.indexOf("\n.acpmux-cloud-welcome {"));
  const own = rule.slice(0, rule.indexOf("}"));
  for (const line of ["inset: 0;", "margin: auto;", "height: fit-content;"]) expect(own).toContain(line);
  expect(own).not.toMatch(/transform|translate/);
});
