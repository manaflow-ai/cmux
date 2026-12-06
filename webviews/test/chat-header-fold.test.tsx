// The chat header keeps the most-used tools visible (Changes, Terminal, Browser) beside the panel
// toggle and "...". Visible header buttons are never duplicated in "..." (no duplicate Changes row),
// and off-by-default header quick tools (New tab / Hide tabs, Files, Split Down) are not dumped into
// "..." unconditionally. Only truly overflowed tools (chat-header-overflow.test.tsx), a user-hidden
// Changes while it applies, or an active Preview fold into "...".
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
// Base UI's menus read these window globals.
const windowKeys = [
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const keys = ["window", "document", "navigator", "IS_REACT_ACT_ENVIRONMENT", ...windowKeys] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let doc: Document;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const source = window as unknown as Record<string, unknown>;
  for (const key of windowKeys)
    scope[key] =
      typeof source[key] === "function" && !/^[A-Z]/.test(key) ? (source[key] as Function).bind(window) : source[key];
  doc = window.document;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const labels = () =>
  [...doc.querySelectorAll(".acpmux-chat-menu-popover .acpmux-chat-menu-item")].map(
    (row) => row.querySelector(".acpmux-chat-menu-label")?.textContent,
  );
const shown = () =>
  [...doc.querySelectorAll(".acpmux-header-tools [data-quick-action]")].map((button) =>
    button.getAttribute("data-quick-action"),
  );

test("the default header shows Changes, Terminal and Browser without duplicating Changes or dumping Hide tabs/Files/Split Down into ...", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ChatHeaderTools } = await import("../src/agent-session/acpmux/header/ChatHeaderTools");
  const { configureQuickActions } = await import("../src/agent-session/acpmux/header/quickActions");
  const { openPicker } = await import("../src/agent-session/acpmux/pickerOpeners");
  const runs: string[] = [];
  const render = (previewUrl?: string) => {
    act(() => root?.unmount());
    root = createRoot(doc.getElementById("root")!);
    act(() =>
      root!.render(
        <ChatHeaderTools
          onTerminal={(mode) => runs.push(`terminal:${mode}`)}
          onSplitDown={(mode) => runs.push(`splitDown:${mode}`)}
          onBrowser={(mode) => runs.push(`browser:${mode}`)}
          hasChanges
          onChanges={(mode) => runs.push(`changes:${mode}`)}
          previewUrl={previewUrl}
          onPreview={(url, mode) => runs.push(`preview:${url}:${mode}`)}
          onFiles={(mode) => runs.push(`files:${mode}`)}
          sideTabs
          onSideTabs={() => runs.push("newTab")}
          summary={null}
          menu={() => [{ key: "fork", label: "Fork", icon: "folder", onSelect: () => runs.push("fork") }]}
        />,
      ),
    );
  };

  configureQuickActions({});
  render(undefined);
  expect(shown()).toEqual(["changes", "terminal", "browser"]);
  await act(async () => void openPicker("Chat actions"));
  // Changes is already visible as a header button; Hide tabs, Files and Split Down stay out of "...".
  expect(labels()).toEqual(["Fork"]);

  // An active local Preview (not shown as a header button) still folds into "...".
  render("http://localhost:5173/");
  await act(async () => void openPicker("Chat actions"));
  expect(labels()).toEqual(["Preview", "Fork"]);
  const rows = () => [...doc.querySelectorAll<HTMLElement>(".acpmux-chat-menu-popover .acpmux-chat-menu-item")];
  await act(async () => rows()[0].click());
  expect(runs).toEqual(["preview:http://localhost:5173/:toggle"]);

  act(() => root?.unmount());
  root = undefined;
  configureQuickActions({});
});

test("a hidden Changes or Preview folds into the chat menu while it applies; the rows read the state as the menu opens", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ChatHeaderTools } = await import("../src/agent-session/acpmux/header/ChatHeaderTools");
  const { HEADER_ACTIONS } = await import("../src/agent-session/acpmux/header/chatHeaderToolsModel");
  const { configureQuickActions } = await import("../src/agent-session/acpmux/header/quickActions");
  const { setHeaderState } = await import("../src/agent-session/acpmux/header/headerState");
  const { openPicker } = await import("../src/agent-session/acpmux/pickerOpeners");
  const runs: string[] = [];
  const render = (props: { hasChanges?: boolean; sideTabs?: boolean; tabTools?: boolean; refresh?: string[] }) => {
    act(() => root?.unmount());
    root = createRoot(doc.getElementById("root")!);
    act(() =>
      root!.render(
        <ChatHeaderTools
          onTerminal={() => {}}
          onBrowser={() => {}}
          hasChanges={props.hasChanges}
          onChanges={(mode) => runs.push(`changes:${mode}`)}
          onPreview={(url, mode) => runs.push(`preview:${url}:${mode}`)}
          sideTabs={props.sideTabs}
          onSideTabs={() => runs.push("newTab")}
          tabTools={props.tabTools}
          summary={null}
          menu={() => [{ key: "fork", label: "Fork", icon: "folder", onSelect: () => runs.push("fork") }]}
          // The App's tab state refresh as "..." opens (pane.tabState).
          onMenuOpen={async () => props.refresh && setHeaderState({ lit: props.refresh })}
        />,
      ),
    );
  };
  const open = async () => {
    await act(async () => void openPicker("Chat actions"));
    return labels();
  };
  act(() => configureQuickActions({ quickActions: ["terminal", "browser"] }));

  // No edits, no page: nothing folds into "...".
  render({});
  expect(await open()).toEqual(["Fork"]);
  // Edits while Changes is hidden from the header bar: Changes folds, Hide tabs does not.
  render({ hasChanges: true, sideTabs: true });
  expect(await open()).toEqual(["Changes", "Fork"]);
  await act(async () => (doc.querySelector(".acpmux-chat-menu-popover .acpmux-chat-menu-item") as HTMLElement).click());
  expect(runs).toEqual(["changes:toggle"]);
  // The diff and the preview opened since this render: the refresh as "..." opens lists both.
  render({ refresh: [HEADER_ACTIONS.changes, HEADER_ACTIONS.preview] });
  expect(await open()).toEqual(["Changes", "Preview", "Fork"]);
  // Quick Chat has no tab tools: nothing folds.
  act(() => setHeaderState({ lit: [] }));
  render({ hasChanges: true, tabTools: false });
  expect(await open()).toEqual(["Fork"]);
  act(() => root?.unmount());
  root = undefined;
  configureQuickActions({});
});
