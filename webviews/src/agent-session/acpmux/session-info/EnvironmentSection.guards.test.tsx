// l10n-allow-file: test fixture session and project paths, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { translate } from "../i18n";
import { EnvironmentSection } from "./EnvironmentSection";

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

function saveButton(): HTMLButtonElement | null {
  return container.querySelector<HTMLButtonElement>("button.acpmux-session-info-link");
}

test("EnvironmentSection resets Saved/Saving state on chat switch and drops stale saves from the prior chat", async () => {
  const pending: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  const onSave = () =>
    new Promise<void>((resolve, reject) => {
      pending.push({ resolve, reject });
    });

  const renderSession = (sessionId: string, cwd: string) =>
    act(() =>
      root!.render(
        <EnvironmentSection summary={{ sessionId, cwd, harness: "claude" }} machineName="Studio Mac" onSave={onSave} />,
      ),
    );

  // Chat A: start saving, then switch to Chat B while Chat A's save is still in flight.
  renderSession("chat-a", "/workspace/repo-a");
  await act(async () => {
    saveButton()!.click();
  });
  expect(saveButton()!.disabled).toBe(true);
  expect(saveButton()!.getAttribute("aria-busy")).toBe("true");

  renderSession("chat-b", "/workspace/repo-b");
  expect(saveButton()!.textContent?.trim()).toBe(translate("sessionInfo.environment.save"));
  expect(saveButton()!.disabled).toBe(false);

  // Stale completion from Chat A must not mark Chat B as Saved.
  await act(async () => {
    pending[0]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(saveButton()!.textContent?.trim()).toBe(translate("sessionInfo.environment.save"));
  expect(saveButton()!.disabled).toBe(false);

  // Save Chat B to completion -> button reads Saved, then switching to Chat C resets back to Save.
  await act(async () => {
    saveButton()!.click();
  });
  await act(async () => {
    pending[1]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(saveButton()!.textContent?.trim()).toBe(translate("artifact.saved"));
  expect(saveButton()!.disabled).toBe(true);

  renderSession("chat-c", "/workspace/repo-c");
  expect(saveButton()!.textContent?.trim()).toBe(translate("sessionInfo.environment.save"));
  expect(saveButton()!.disabled).toBe(false);
});
