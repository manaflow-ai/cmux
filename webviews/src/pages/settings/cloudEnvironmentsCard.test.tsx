// Settings > Projects & Setup (#47676): the page lists the account's Cloud environments through
// `cmux.settings.cloud_environment` (the composer's editor requests, served by the platform), the Default
// first and open, and shows the picked one's whole setup beside the list; a save sends only what changed and
// the list follows. New environment creates one by name and opens it. Signed out, the page asks for nothing
// and offers the account's sign-in; with Cloud off it explains instead.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { ProtocolError } from "../../protocol/errors";
import type { MockSettingsProvider } from "./mockProvider";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click } = await import("./testing");
const { mockDefaultEnvironment, mockTeamEnvironment } = await import("./mockCloudEnvironments");
const { mockCmuxAccount } = await import("./mockProvider");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="cloudEnvironments"]')!;
const methods = (provider: MockSettingsProvider) => provider.cloudEnvironments.calls.map((call) => call.method);
// The editor auto-saves on blur or after a short pause; no Save / Cancel buttons.
const nameField = () => document.querySelector<HTMLInputElement>('[data-project-setup-part="overview"] input')!;
const pickerButton = (container: HTMLElement) =>
  card(container).querySelector<HTMLButtonElement>(".select .ui-select-button")!;
const pickerNative = (container: HTMLElement) => card(container).querySelector<HTMLSelectElement>(".select select")!;

async function openPicker(container: HTMLElement) {
  await click(pickerButton(container));
  await settle();
  return Array.from(document.querySelectorAll<HTMLElement>('[role="menuitemradio"]'));
}

async function open(setup?: (provider: MockSettingsProvider) => void, path = "/settings/cloud") {
  const page = await renderPage({ path, setup });
  // The account row is read first; then the list, then the Default.
  for (let index = 0; index < 3; index += 1) await settle();
  return page;
}

test("legacy /settings/projects route redirects to Settings > Cloud with Cloud environments below Cloud Workspaces", async () => {
  const page = await open(undefined, `/settings/projects?focus=${mockTeamEnvironment.id}`);
  expect(page.container.querySelector('[data-section="cloud"]')).not.toBeNull();
  expect(page.container.querySelector('[data-card="environmentVault"]')).toBeNull();
  expect(pickerButton(page.container).textContent).toBe("web · Team");
  page.unmount();
});

test("the page picks the Default first in the dropdown (team scope only) and opens it flat with auto-save", async () => {
  const page = await open();
  expect(methods(page.provider)).toEqual(["cloud.environment.list", "cloud.environment.get"]);
  expect(pickerButton(page.container).textContent).toBe("Default");
  expect(pickerButton(page.container).textContent).not.toContain("Personal");
  expect(pickerButton(page.container).textContent).not.toContain("Setup worked out per repository");
  const nativeOptions = Array.from(pickerNative(page.container).options);
  expect(nativeOptions.map((option) => option.value)).toEqual([mockDefaultEnvironment.id, mockTeamEnvironment.id]);
  expect(nativeOptions[0]!.textContent).toBe("Default");
  expect(nativeOptions[1]!.textContent).toBe("web · Team");
  const items = await openPicker(page.container);
  expect(items).toHaveLength(2);
  expect(items[0]!.getAttribute("aria-checked")).toBe("true");
  // Close dropdown before inspecting editor.
  await click(items[0]!);
  await settle();
  const parts = Array.from(card(page.container).querySelectorAll<HTMLElement>("[data-project-setup-part]"));
  expect(parts.map((part) => part.dataset.projectSetupPart)).toEqual([
    "overview",
    "variables",
    "script",
    "network",
    "secrets",
  ]);
  // The Default keeps its name.
  expect(nameField().readOnly).toBe(true);
  // Values never go into a web swap's hand-off.
  expect(card(page.container).querySelector(".project-setup-editor form")!.hasAttribute("data-cmux-sensitive")).toBe(
    true,
  );
  // Save appears only when edited; no Discard clutter.
  expect(document.querySelector('[data-environments="save"]')).toBeNull();
  expect(document.querySelector('[data-environments="discard"]')).toBeNull();
  page.unmount();
});

test("editing the setup script auto-saves only the changed field and keeps the editor open", async () => {
  const page = await open();
  const textarea = document.querySelector<HTMLTextAreaElement>(".env-code textarea")!;
  await changeValue(textarea, "pnpm install\n");
  await act(async () => {
    textarea.dispatchEvent(new window.FocusEvent("focusout", { bubbles: true }));
  });
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: { id: mockDefaultEnvironment.id, patch: { setup_script: "pnpm install\n" } },
  });
  expect(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!.value).toBe("pnpm install\n");
  page.unmount();
});

test("a blur without a user gesture keeps edits without flashing an error, and clicking Save writes cleanly", async () => {
  let refuseOnce = true;
  const page = await open((provider) => {
    const origRun = provider.cloudEnvironments.run.bind(provider.cloudEnvironments);
    provider.cloudEnvironments.run = (call) => {
      if (call.method === "cloud.environment.update" && refuseOnce) {
        refuseOnce = false;
        throw new ProtocolError("cmux.settings.user_only", "only you can change your Cloud environments");
      }
      return origRun(call);
    };
  });
  const textarea = document.querySelector<HTMLTextAreaElement>(".env-code textarea")!;
  await changeValue(textarea, "bun install\n");
  await act(async () => {
    textarea.dispatchEvent(new window.FocusEvent("focusout", { bubbles: true }));
  });
  await settle();
  expect(document.querySelector('[role="alert"]')).toBeNull();
  const saveBtn = document.querySelector<HTMLButtonElement>('[data-environments="save"]')!;
  expect(saveBtn).not.toBeNull();
  await click(saveBtn);
  await settle();
  expect(document.querySelector('[data-environments="save"]')).toBeNull();
  expect(document.querySelector('[data-environments="saved"]')).not.toBeNull();

  // Network access uses a Settings Switch toggle and reveals package managers + domains when limited.
  const fullToggle = document.querySelector<HTMLButtonElement>('[data-project-setup-network-full] [role="switch"]')!;
  expect(fullToggle.getAttribute("aria-checked")).toBe("true");
  expect(document.querySelector("[data-project-setup-network-packages]")).toBeNull();
  await click(fullToggle);
  await settle();
  expect(document.querySelector("[data-project-setup-network-packages]")).not.toBeNull();
  expect(document.querySelector("[data-project-setup-network-domains]")).not.toBeNull();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: {
      id: mockDefaultEnvironment.id,
      patch: { network: { mode: "limited", package_managers: true, domains: [] } },
    },
  });
  page.unmount();
});

test("picking another environment from the dropdown switches all fields to it, and nested directory env vars auto-save", async () => {
  const page = await open();
  const items = await openPicker(page.container);
  await click(items[1]!);
  await settle();
  expect(page.provider.cloudEnvironments.calls.at(-1)).toEqual({
    method: "cloud.environment.get",
    params: { id: mockTeamEnvironment.id },
  });
  expect(pickerButton(page.container).textContent).toBe("web · Team");
  expect(nameField().readOnly).toBe(false);
  expect(nameField().value).toBe(mockTeamEnvironment.name);
  expect(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!.value).toBe(
    mockTeamEnvironment.setup_script ?? "",
  );

  // Add a nested directory tab (`apps/web`) and enter a scoped variable.
  await click(document.querySelector<HTMLButtonElement>("[data-project-setup-dir-add]")!);
  const dirInput = document.querySelector<HTMLInputElement>("[data-project-setup-dir-input]")!;
  await changeValue(dirInput, "apps/web");
  await act(async () => {
    dirInput.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settle();
  expect(document.querySelector('[data-project-setup-dir="apps/web"]')?.getAttribute("aria-selected")).toBe("true");
  const nestedKey = document.querySelector<HTMLInputElement>('[data-project-setup-nested-key="blank"]')!;
  await changeValue(nestedKey, "PUBLIC_URL");
  const nestedVal = document.querySelector<HTMLInputElement>('[data-project-setup-nested-value="PUBLIC_URL"]')!;
  await changeValue(nestedVal, "https://web.local");
  await act(async () => {
    nestedVal.dispatchEvent(new window.FocusEvent("focusout", { bubbles: true }));
  });
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: {
      id: mockTeamEnvironment.id,
      patch: { files: [{ path: "apps/web/.env", content: "PUBLIC_URL=https://web.local\n" }] },
    },
  });

  // Double-clicking a nested folder tab renames it and moves its .env file.
  const webTab = document.querySelector<HTMLButtonElement>('[data-project-setup-dir="apps/web"]')!;
  await act(async () => {
    webTab.dispatchEvent(new window.MouseEvent("dblclick", { bubbles: true }));
  });
  await settle();
  const renameInput = document.querySelector<HTMLInputElement>('[data-project-setup-dir-rename="apps/web"]')!;
  await changeValue(renameInput, "packages/web");
  await act(async () => {
    renameInput.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settle();
  expect(document.querySelector('[data-project-setup-dir="packages/web"]')?.getAttribute("aria-selected")).toBe("true");
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: {
      id: mockTeamEnvironment.id,
      patch: { files: [{ path: "packages/web/.env", content: "PUBLIC_URL=https://web.local\n" }] },
    },
  });
  page.unmount();
});

test("New environment creates one by name, lists it in the dropdown and opens it", async () => {
  const page = await open();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="add"]')!);
  const form = () => card(page.container).querySelector<HTMLElement>('[data-environments-form="new"]');
  expect(form()!.querySelector<HTMLButtonElement>('[data-environments="create"]')!.disabled).toBe(true);
  await changeValue(form()!.querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "  docs ");
  await click(form()!.querySelector<HTMLButtonElement>('[data-environments="create"]')!);
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.create",
    params: { environment: { name: "docs", setup_script: null } },
  });
  expect(form()).toBeNull();
  expect(pickerButton(page.container).textContent).toContain("docs");
  // The editor is open on the new environment, its name editable.
  expect(nameField().value).toBe("docs");
  expect(nameField().readOnly).toBe(false);
  page.unmount();
});

test("signed out, the page asks for nothing and offers the account's sign-in", async () => {
  const page = await open((provider) => {
    provider.accounts = { ...provider.accounts, cmux: mockCmuxAccount.signedOut };
  });
  expect(card(page.container).querySelector<HTMLElement>("[data-access]")!.dataset.access).toBe("signIn");
  expect(page.provider.cloudEnvironments.calls).toEqual([]);
  expect(card(page.container).querySelector("[data-environment]")).toBeNull();
  expect(card(page.container).querySelector(".project-setup-editor")).toBeNull();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-account-button="cmux.signIn"]')!);
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.signIn" });
  // Still signing in: still nothing read.
  expect(page.provider.cloudEnvironments.calls).toEqual([]);
  page.unmount();
});

test("signing out while open closes the editor and drops what was typed", async () => {
  const page = await open();
  await click(document.querySelector<HTMLButtonElement>('[data-project-setup-part="secrets"] .env-add')!);
  const secretValue = () =>
    document.querySelector<HTMLInputElement>('[data-project-setup-part="secrets"] input[type="password"]');
  await changeValue(secretValue()!, "sk-live-123");
  await act(async () => {
    await page.store.runAccounts({ action: "cmux.signOut" });
  });
  await settle();
  expect(card(page.container).querySelector<HTMLElement>("[data-access]")!.dataset.access).toBe("signIn");
  expect(secretValue()).toBeNull();
  expect(card(page.container).innerHTML).not.toContain("sk-live-123");
  page.unmount();
});

test("with Cloud off the page explains instead of listing, and Refresh asks again", async () => {
  const page = await open((provider) => {
    provider.cloudEnvironments.disabled = true;
  });
  expect(card(page.container).querySelector("[data-environments-unavailable]")).not.toBeNull();
  expect(card(page.container).querySelector('[data-environments="add"]')).toBeNull();
  page.provider.cloudEnvironments.disabled = false;
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  const items = await openPicker(page.container);
  expect(items).toHaveLength(2);
  page.unmount();
});

test("a failed read says so, and Refresh reads again", async () => {
  const page = await open((provider) => {
    provider.cloudEnvironments.environments = [];
  });
  expect(card(page.container).querySelector("[data-environments-empty]")).not.toBeNull();
  page.provider.cloudEnvironments.run = () => {
    throw Object.assign(new Error("down"), { code: "cloud_environment.unavailable" });
  };
  await act(async () => {
    card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!.click();
  });
  await settle();
  expect(card(page.container).querySelector("[data-environments-error]")!.textContent).toBe(
    "Couldn't read your Cloud environments. Try Refresh.",
  );
  page.unmount();
});

test("an older list reply that lands after a newer one does not overwrite it", async () => {
  const page = await open();
  // First select the team environment, rename it so auto-save triggers a list refresh that stalls; then click Refresh.
  const items = await openPicker(page.container);
  await click(items[1]!);
  await settle();
  let answerStale: (rows: unknown) => void = () => {};
  let reads = 0;
  const fresh = page.provider.cloudEnvironments.run.bind(page.provider.cloudEnvironments);
  page.provider.cloudEnvironments.run = (call) => {
    if (call.method === "cloud.environment.list" && reads++ === 0)
      return new Promise((resolve) => {
        answerStale = resolve;
      });
    return fresh(call);
  };
  await changeValue(nameField(), "web-renamed");
  await act(async () => {
    nameField().dispatchEvent(new window.FocusEvent("focusout", { bubbles: true }));
  });
  await settle();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  expect(reads).toBe(2);
  expect(pickerButton(page.container).textContent).toContain("web-renamed");
  await act(async () => {
    answerStale([]);
  });
  await settle();
  expect(card(page.container).querySelector("[data-environments-empty]")).toBeNull();
  expect(pickerButton(page.container).textContent).toContain("web-renamed");
  page.unmount();
});
