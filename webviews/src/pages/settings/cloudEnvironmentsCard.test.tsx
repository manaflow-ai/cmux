// Settings > Cloud > Environments (#47676; Projects & Setup until the Settings audit folded it into Cloud): the card lists the account's Cloud environments through
// `cmux.settings.cloud_environment` (the composer's editor requests, served by the platform), the Default
// first and open, and shows the picked one's whole setup beside the list; a save sends only what changed and
// the list follows. New environment creates one by name and opens it. Signed out, the page asks for nothing
// and offers the account's sign-in; with Cloud off it explains instead.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { MockSettingsProvider } from "./mockProvider";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click } = await import("./testing");
const { mockDefaultEnvironment, mockTeamEnvironment } = await import("./mockCloudEnvironments");
const { mockCmuxAccount } = await import("./mockProvider");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="cloudEnvironments"]')!;
const methods = (provider: MockSettingsProvider) => provider.cloudEnvironments.calls.map((call) => call.method);
// The editor's footer: Discard and Save.
const editorSave = () => document.querySelector<HTMLButtonElement>('[data-environments="save"]')!;
const editorDiscard = () => document.querySelector<HTMLButtonElement>('[data-environments="discard"]')!;
const nameField = () => document.querySelector<HTMLInputElement>('[data-project-setup-part="overview"] input')!;
const row = (container: HTMLElement, id: string) =>
  card(container).querySelector<HTMLButtonElement>(`[data-environment="${id}"]`)!;

async function open(setup?: (provider: MockSettingsProvider) => void) {
  const page = await renderPage({ path: "/settings/cloudEnvironments", setup });
  // The account row is read first; then the list, then the Default.
  for (let index = 0; index < 3; index += 1) await settle();
  return page;
}

test("the page lists the Default first, marked, and opens it with every part on one page", async () => {
  const page = await open();
  expect(methods(page.provider)).toEqual(["cloud.environment.list", "cloud.environment.get"]);
  const rows = Array.from(card(page.container).querySelectorAll<HTMLElement>("[data-environment]"));
  expect(rows.map((row) => row.dataset.environment)).toEqual([mockDefaultEnvironment.id, mockTeamEnvironment.id]);
  // The Default is named for whose it is, with a Default tag, never "Default · Default" (Settings audit).
  expect(rows[0]!.querySelector(".row-title")!.firstChild?.textContent).toBe("Personal");
  expect(rows[0]!.querySelector('[data-environment-badge="default"]')!.textContent).toBe("Default");
  expect(rows[0]!.querySelector("[data-environment-details]")!.textContent).toBe("Setup worked out per repository");
  expect(rows[0]!.getAttribute("aria-current")).toBe("true");
  expect(rows[1]!.querySelector('[data-environment-badge="default"]')).toBeNull();
  expect(rows[1]!.querySelector("[data-environment-details]")!.textContent).toBe("Team · Custom setup script");
  const parts = Array.from(card(page.container).querySelectorAll<HTMLElement>("[data-project-setup-part]"));
  // The Default can't be renamed: no Name row. Its heading is just its name.
  expect(parts.map((part) => part.dataset.projectSetupPart)).toEqual(["script", "variables", "secrets", "network"]);
  expect(document.querySelector('[data-project-setup-part="overview"]')).toBeNull();
  expect(card(page.container).querySelector(".project-setup-editor h3")?.textContent).toBe("Personal");
  // Values never go into a web swap's hand-off.
  expect(card(page.container).querySelector(".project-setup-editor form")!.hasAttribute("data-cmux-sensitive")).toBe(
    true,
  );
  // Nothing changed yet: Discard and Save wait for an edit.
  expect(editorSave().disabled).toBe(true);
  expect(editorDiscard().disabled).toBe(true);
  page.unmount();
});

test("Save sends only the changed setup script, then the list follows and the editor stays open", async () => {
  const page = await open();
  await changeValue(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!, "pnpm install\n");
  await click(editorSave());
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: { id: mockDefaultEnvironment.id, patch: { setup_script: "pnpm install\n" } },
  });
  expect(methods(page.provider).slice(-2).sort()).toEqual(["cloud.environment.get", "cloud.environment.list"]);
  expect(row(page.container, mockDefaultEnvironment.id).querySelector("[data-environment-details]")!.textContent).toBe(
    "Custom setup script",
  );
  expect(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!.value).toBe("pnpm install\n");
  page.unmount();
});

test("picking another environment opens it; Discard reads it again", async () => {
  const page = await open();
  await click(row(page.container, mockTeamEnvironment.id));
  await settle();
  expect(page.provider.cloudEnvironments.calls.at(-1)).toEqual({
    method: "cloud.environment.get",
    params: { id: mockTeamEnvironment.id },
  });
  expect(row(page.container, mockTeamEnvironment.id).getAttribute("aria-current")).toBe("true");
  expect(nameField().readOnly).toBe(false);
  await changeValue(nameField(), "renamed");
  await click(editorDiscard());
  await settle();
  expect(methods(page.provider)).not.toContain("cloud.environment.update");
  expect(nameField().value).toBe(mockTeamEnvironment.name);
  page.unmount();
});

test("New environment creates one by name, lists it and opens it", async () => {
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
  const names = Array.from(card(page.container).querySelectorAll("[data-environment] .row-title")).map(
    (title) => title.firstChild?.textContent,
  );
  expect(names).toContain("docs");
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
  expect(card(page.container).querySelectorAll("[data-environment]")).toHaveLength(2);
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
  // The read Discard starts stalls and answers a stale, empty list; Refresh's answers at once.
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
  await changeValue(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!, "make\n");
  await click(editorDiscard());
  await settle();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  expect(reads).toBe(2);
  expect(card(page.container).querySelectorAll("[data-environment]")).toHaveLength(2);
  await act(async () => {
    answerStale([]);
  });
  await settle();
  expect(card(page.container).querySelector("[data-environments-empty]")).toBeNull();
  expect(card(page.container).querySelectorAll("[data-environment]")).toHaveLength(2);
  page.unmount();
});

test("a team's Default is named for the active team; with none it says Team", async () => {
  const teamDefault = { ...mockTeamEnvironment, id: "env_0000000000000000000000f3", name: "Default", is_default: true };
  const page = await open((provider) => {
    provider.cloudEnvironments.environments = [mockDefaultEnvironment, teamDefault];
    const teams = provider.accounts.teams!;
    provider.accounts = {
      ...provider.accounts,
      teams: { ...teams, options: teams.options.map((option) => ({ ...option, active: option.id === "team-acme" })) },
    };
  });
  const title = (id: string) => row(page.container, id).querySelector(".row-title")!.firstChild?.textContent;
  expect(title(mockDefaultEnvironment.id)).toBe("Personal");
  expect(title(teamDefault.id)).toBe("Acme");
  page.unmount();
});

test("Limited network access says it is not enforced yet", async () => {
  const page = await open();
  const limited = document.querySelector<HTMLInputElement>('.env-modes input[aria-label^="Limited"]')!;
  expect(limited.getAttribute("aria-label")).toBe("Limited (not enforced yet)");
  await click(limited);
  expect(document.querySelector(".env-note")!.textContent).toContain("not yet enforced");
  page.unmount();
});
