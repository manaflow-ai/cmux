// Settings > Environments (#47676, #76199): the page lists the account's Cloud environments (Default first)
// alongside local project folders (from `worktree.list`), and clicking any row drills into its dedicated
// setup subpage (overview/name/repo, environment variables with nested .env directory tabs, setup script,
// network access toggles, and network secrets). Deep links (`projects/<envId>-<section>`) open directly
// into the matching environment's subpage and scroll to that exact section.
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
const nameField = () => document.querySelector<HTMLInputElement>('[data-project-setup-part="overview"] input')!;
const envRow = (container: HTMLElement, id: string) =>
  card(container).querySelector<HTMLButtonElement>(`[data-environment-row="${id}"]`)!;

async function open(setup?: (provider: MockSettingsProvider) => void, path = "/settings/projects") {
  const page = await renderPage({ path, setup });
  for (let index = 0; index < 3; index += 1) await settle();
  return page;
}

test("Settings > Environments lists configured environments and local project folders, and drills into a subpage on click", async () => {
  const page = await open();
  expect(page.container.querySelector('[data-section="projects"]')).not.toBeNull();
  expect(page.container.querySelector("h1")?.textContent).toBe("Environments");
  expect(card(page.container).querySelector('[data-environments-view="list"]')).not.toBeNull();
  expect(methods(page.provider)).toEqual(["cloud.environment.list"]);

  const envRows = [...card(page.container).querySelectorAll<HTMLButtonElement>("[data-environment-row]")];
  expect(envRows.map((row) => row.dataset.environmentRow)).toEqual([
    mockDefaultEnvironment.id,
    mockTeamEnvironment.id,
  ]);
  expect(envRows[0]!.textContent).toContain("Default");
  expect(envRows[1]!.textContent).toContain("web");
  expect(envRows[1]!.textContent).toContain("Team");

  // Local project folders from `worktree.list` appear below configured environments.
  const folderRows = [...card(page.container).querySelectorAll<HTMLButtonElement>("[data-project-folder-row]")];
  expect(folderRows.length).toBeGreaterThan(0);

  // Clicking Default opens its dedicated subpage with all setup sections and a Back button.
  await click(envRow(page.container, mockDefaultEnvironment.id));
  await settle();
  expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
  expect(methods(page.provider)).toEqual(["cloud.environment.list", "cloud.environment.get"]);
  const parts = Array.from(card(page.container).querySelectorAll<HTMLElement>("[data-project-setup-part]"));
  expect(parts.map((part) => part.dataset.projectSetupPart)).toEqual([
    "overview",
    "variables",
    "script",
    "network",
    "secrets",
  ]);
  expect(nameField().readOnly).toBe(true);
  expect(card(page.container).querySelector(".project-setup-editor form")!.hasAttribute("data-cmux-sensitive")).toBe(
    true,
  );
  expect(document.querySelector('[data-environments="save"]')).toBeNull();

  // Back button returns to the Environments list.
  const back = card(page.container).querySelector<HTMLButtonElement>('[data-environments="back"]')!;
  expect(back.textContent).toContain("Environments");
  await click(back);
  await settle();
  expect(card(page.container).querySelector('[data-environments-view="list"]')).not.toBeNull();
  page.unmount();
});

test("deep-linking to a project and section opens directly in its subpage and scrolls to that exact section", async () => {
  const scrolled: string[] = [];
  const origScroll = window.HTMLElement.prototype.scrollIntoView;
  window.HTMLElement.prototype.scrollIntoView = function scrollIntoView(this: HTMLElement) {
    if (this.dataset.projectSetupPart) scrolled.push(this.dataset.projectSetupPart);
  };
  try {
    const page = await open(undefined, `/settings/projects?focus=${mockTeamEnvironment.id}-network`);
    expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
    expect(card(page.container).querySelector<HTMLElement>("[data-environment-active]")?.dataset.environmentActive).toBe(
      mockTeamEnvironment.id,
    );
    expect(nameField().value).toBe(mockTeamEnvironment.name);
    expect(scrolled).toContain("network");
    page.unmount();
  } finally {
    window.HTMLElement.prototype.scrollIntoView = origScroll;
  }
});

test("clicking an unconfigured local project folder creates its environment and opens its subpage", async () => {
  const page = await open();
  const folder = card(page.container).querySelector<HTMLButtonElement>("[data-project-folder-row]")!;
  const projectName = folder.querySelector(".row-title")!.textContent!;
  await click(folder);
  await settle();
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.create",
    params: { environment: { name: projectName, setup_script: null } },
  });
  expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
  expect(nameField().value).toBe(projectName);
  page.unmount();
});

test("editing the setup script auto-saves only the changed field and keeps the editor open", async () => {
  const page = await open(undefined, `/settings/projects?focus=${mockDefaultEnvironment.id}-script`);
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
  }, `/settings/projects?focus=${mockDefaultEnvironment.id}`);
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

test("opening a team environment subpage edits nested directory env vars and double-click rename auto-saves", async () => {
  const page = await open();
  await click(envRow(page.container, mockTeamEnvironment.id));
  await settle();
  expect(page.provider.cloudEnvironments.calls.at(-1)).toEqual({
    method: "cloud.environment.get",
    params: { id: mockTeamEnvironment.id },
  });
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

test("Add environment accepts a plain name or owner/repo and opens the new subpage", async () => {
  const page = await open();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="add"]')!);
  const form = () => card(page.container).querySelector<HTMLElement>('[data-environments-form="new"]');
  expect(form()!.querySelector<HTMLButtonElement>('[data-environments="create"]')!.disabled).toBe(true);
  await changeValue(form()!.querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "manaflow-ai/docs");
  await click(form()!.querySelector<HTMLButtonElement>('[data-environments="create"]')!);
  await settle();
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.create",
    params: { environment: { name: "docs", setup_script: null } },
  });
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: { id: "env_000000000000000000000003", patch: { repo: "manaflow-ai/docs" } },
  });
  expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
  expect(nameField().value).toBe("docs");
  expect(nameField().readOnly).toBe(false);
  expect(
    card(page.container).querySelector<HTMLInputElement>("[data-project-setup-repo] input")!.value,
  ).toBe("manaflow-ai/docs");
  page.unmount();
});

test("signed out, the page asks for nothing and offers the account's sign-in", async () => {
  const page = await open((provider) => {
    provider.accounts = { ...provider.accounts, cmux: mockCmuxAccount.signedOut };
  });
  expect(card(page.container).querySelector<HTMLElement>("[data-access]")!.dataset.access).toBe("signIn");
  expect(page.provider.cloudEnvironments.calls).toEqual([]);
  expect(card(page.container).querySelector("[data-environment-row]")).toBeNull();
  expect(card(page.container).querySelector(".project-setup-editor")).toBeNull();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-account-button="cmux.signIn"]')!);
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.signIn" });
  expect(page.provider.cloudEnvironments.calls).toEqual([]);
  page.unmount();
});

test("signing out while open closes the editor and drops what was typed", async () => {
  const page = await open(undefined, `/settings/projects?focus=${mockDefaultEnvironment.id}`);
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
  expect(card(page.container).querySelectorAll("[data-environment-row]")).toHaveLength(2);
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
  const page = await open(undefined, `/settings/projects?focus=${mockTeamEnvironment.id}`);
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
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="back"]')!);
  await settle();
  expect(envRow(page.container, mockTeamEnvironment.id).textContent).toContain("web-renamed");
  await act(async () => {
    answerStale([]);
  });
  await settle();
  expect(card(page.container).querySelector("[data-environments-empty]")).toBeNull();
  expect(envRow(page.container, mockTeamEnvironment.id).textContent).toContain("web-renamed");
  page.unmount();
});
