// Sign in with ChatGPT is the browser OAuth sign-in (acpmux `chatgpt.begin`: Codex's own client, PKCE,
// a loopback callback that shows cmux's page), in Settings > Models and in Cloud Models. The device
// code form is off (`chatgptSignIn.device`). #54956 replaced this browser sign-in with the device code
// in every ChatGPT dialog; these tests fail if a dialog goes back to it.
import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { mockModels } from "./mockModels";
import type { ModelsState } from "./ops";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, click, settle } = await import("./testing");
const { chatgptSignIn, providerById, usesDeviceForm } = await import("./providerCatalog");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const render = async (models: ModelsState, path = "/settings/models") => {
  page = await renderPage({
    path,
    setup: (provider) => {
      provider.models = structuredClone(models);
    },
  });
  return page;
};
const card = (rendered: Rendered) =>
  rendered.container.querySelector<HTMLElement>('[data-card="models"], [data-card="cloudModels"]')!;
const action = (scope: ParentNode, id: string) =>
  scope.querySelector<HTMLButtonElement>(`[data-models-action="${id}"]`);
const panel = () => document.querySelector<HTMLElement>("[data-models-dialog]");
const add = () => document.querySelector<HTMLButtonElement>("[data-models-add]")!;
const pick = async (id: string) => {
  await click(add());
  await click(document.querySelector<HTMLElement>(`[data-models-catalog] [data-models-choice="${id}"]`)!);
};
/** A row's sign-in again: its menu's Sign in again, or (Cloud rows that edit in one dialog) Edit, then Reconnect. */
const reconnect = async (rendered: Rendered, connection: string) => {
  await click(card(rendered).querySelector<HTMLElement>(`[data-menu="connection-${connection}"]`)!);
  const again = document.querySelector<HTMLElement>('[role="menuitem"][data-value="signInAgain"]');
  if (again) return click(again);
  await click(document.querySelector<HTMLElement>('[role="menuitem"][data-value="edit"]')!);
  await click(panel()!.querySelector<HTMLElement>('[data-models-action="reconnect"]')!);
};
const press = (node: Element, key: string) =>
  act(async () => node.dispatchEvent(new KeyboardEvent("keydown", { bubbles: true, cancelable: true, key })));

test("the device code form is off for ChatGPT only", () => {
  expect(chatgptSignIn.device).toBe(false);
  expect(usesDeviceForm("chatgpt")).toBe(false);
  // Other plans keep their device sign-in.
  expect(usesDeviceForm("kimi")).toBe(true);
  expect(usesDeviceForm("grok")).toBe(true);
  expect(providerById("chatgpt")?.kind).toBe("subscription");
});

test.each(["models", "cloud"])("Connect ChatGPT in %s is Sign in with ChatGPT in the browser", async (section) => {
  const rendered = await render(mockModels.empty, `/settings/${section}`);
  await pick("chatgpt");
  const dialog = panel()!;
  expect(dialog.textContent).toContain("Sign in with ChatGPT in the browser to connect.");
  expect(action(dialog, "connectChatGPTDevice")).toBeNull();
  expect(dialog.querySelector("[data-chatgpt-device]")).toBeNull();
  const start = action(dialog, "connectChatGPT")!;
  expect(start.textContent).toBe("Sign in with ChatGPT");
  await click(start);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT" }]);
  // The browser wait, with Cancel; no device code anywhere.
  expect(panel()?.querySelector('[data-chatgpt="pending"]')?.textContent).toContain(
    "Waiting for you to sign in to ChatGPT",
  );
  expect(panel()?.querySelector("code")).toBeNull();
  // The approve signs the account in: the attempt ends and the plan row shows; the dialog closes.
  await act(async () => rendered.provider.setModels(mockModels.chatgptForCloud));
  await settle();
  expect(panel()).toBeNull();
  expect(card(rendered).querySelectorAll('[data-connection="chatgpt"]').length).toBe(1);
});

test("Escape during the browser sign-in cancels its attempt", async () => {
  const rendered = await render(mockModels.empty, "/settings/cloud");
  await pick("chatgpt");
  await click(action(panel()!, "connectChatGPT")!);
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT" }, { action: "cancelChatGPT" }]);
  expect(panel()).toBeNull();
});

test("an earlier browser failure says why and offers Try again", async () => {
  const rendered = await render({ ...mockModels.empty, chatgpt: mockModels.chatgptError.chatgpt }, "/settings/cloud");
  await pick("chatgpt");
  const retry = action(panel()!, "retryChatGPT")!;
  expect(panel()?.querySelector("[role=alert]")).not.toBeNull();
  expect(retry.textContent).toBe("Try again");
  await click(retry);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT" }]);
});

test("Sign in again on a ChatGPT row signs that account in in the browser, and Escape cancels it", async () => {
  const rendered = await render(mockModels.chatgptSignedOut, "/settings/cloud");
  const plan = mockModels.chatgptSignedOut.personal.connections.find((c) => c.kind === "chatgpt-plan")!;
  await reconnect(rendered, plan.id);
  await click(action(panel()!, "connectChatGPT")!);
  expect(rendered.provider.modelRuns).toEqual([{ action: "connectChatGPT", id: plan.id }]);
  expect(panel()?.querySelector('[data-chatgpt="pending"]')).not.toBeNull();
  await press(panel()!.querySelector("h2")!, "Escape");
  expect(rendered.provider.modelRuns.at(-1)).toEqual({ action: "cancelChatGPT" });
});

test.each([false, true])(
  "signing a disabled, signed-out ChatGPT plan in again turns it on for Cloud only in Cloud Models (%s)",
  async (cloud) => {
    const models = structuredClone(mockModels.chatgptSignedOut);
    const plan = models.personal.connections.find((c) => c.kind === "chatgpt-plan")!;
    plan.enabled = false;
    const rendered = await render(models, cloud ? "/settings/cloud" : "/settings/models");
    await reconnect(rendered, plan.id);
    await click(action(panel()!, "connectChatGPT")!);
    expect(rendered.provider.modelRuns).toEqual([
      { action: "connectChatGPT", id: plan.id, ...(cloud && { servesCloud: true }) },
    ]);
  },
);
