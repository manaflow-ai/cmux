// Settings > Environments (#47676, #76199): the page always renders the search bar first (including while
// loading), pins `No folder · Default` and `+ Add project…` (picker menu) at the top, and populates the
// list only with already configured environments linked with their local project/repo icons and metadata,
// drilling into a clean subpage with single-container cards and bottom `+ Add secret` action.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { ProtocolError } from "../../protocol/errors";
import type { MockSettingsProvider } from "./mockProvider";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click, ops } = await import("./testing");
const { mockDefaultEnvironment, mockTeamEnvironment } = await import("./mockCloudEnvironments");
const { mockCmuxAccount } = await import("./mockProvider");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="cloudEnvironments"]')!;
const methods = (provider: MockSettingsProvider) => provider.cloudEnvironments.calls.map((call) => call.method);
const envRow = (container: HTMLElement, id: string) =>
  card(container).querySelector<HTMLButtonElement>(`[data-environment-row="${id}"]`)!;
const heroTitle = (container: HTMLElement) =>
  card(container).querySelector<HTMLElement>(".project-setup-hero-title")?.textContent ?? "";

async function open(setup?: (provider: MockSettingsProvider) => void, path = "/settings/projects") {
  const page = await renderPage({ path, setup });
  for (let index = 0; index < 3; index += 1) await settle();
  return page;
}

test("Settings > Environments pins Add project… at top, lists only environments with setup, and drills into a clean subpage", async () => {
  const page = await open();
  expect(page.container.querySelector('[data-section="projects"]')).not.toBeNull();
  expect(page.container.querySelector("h1")?.textContent).toBe("Environments");
  expect(card(page.container).querySelector('[data-environments-view="list"]')).not.toBeNull();
  expect(card(page.container).querySelector('[data-environments="search"]')).not.toBeNull();
  expect(methods(page.provider)).toEqual(["cloud.environment.list"]);

  // Unconfigured local folders and unconfigured Default (No folder) stay out of the initial list;
  // Add project… sits at the very top above environments that already have setup.
  expect(card(page.container).querySelectorAll("[data-project-folder-row]")).toHaveLength(0);
  expect(card(page.container).querySelector("[data-environment-no-folder]")).toBeNull();
  const rows = [...card(page.container).querySelectorAll<HTMLElement>(".project-setup-list-row")];
  expect(rows).toHaveLength(2);
  expect(rows[0]?.dataset.menu).toBe("environments-add-row");
  expect(rows[1]?.dataset.environmentRow).toBe(mockTeamEnvironment.id);

  // Unconfigured No folder is offered inside the Add project… menu and opens its clean subpage.
  await click(rows[0] as HTMLButtonElement);
  await settle();
  const addNoFolder = document.querySelector<HTMLElement>('[data-value="add-no-folder"]')!;
  expect(addNoFolder).not.toBeNull();
  await click(addNoFolder);
  await settle();
  expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
  expect(heroTitle(page.container)).toBe("No folder");
  expect(card(page.container).querySelector(".project-setup-hero .badge")).toBeNull();
  expect(methods(page.provider)).toEqual(["cloud.environment.list", "cloud.environment.get"]);
  const parts = Array.from(card(page.container).querySelectorAll<HTMLElement>("[data-project-setup-part]"));
  expect(parts.map((part) => part.dataset.projectSetupPart)).toEqual([
    "overview",
    "variables",
    "script",
    "network",
    "secrets",
  ]);
  expect(card(page.container).querySelector('[data-project-setup-part="overview"] input')).toBeNull();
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

test("No folder appears in the initial list below Add project… once it has env vars configured", async () => {
  const page = await open((provider) => {
    provider.cloudEnvironments.environments = [
      { ...mockDefaultEnvironment, env_vars: [{ name: "APP_ENV", value: "prod" }] },
      mockTeamEnvironment,
    ];
  });
  const rows = [...card(page.container).querySelectorAll<HTMLElement>(".project-setup-list-row")];
  expect(rows[0]?.dataset.menu).toBe("environments-add-row");
  expect(rows[1]?.hasAttribute("data-environment-no-folder")).toBe(true);
  expect(rows[1]?.textContent).toContain("1 var");
  expect(rows[2]?.dataset.environmentRow).toBe(mockTeamEnvironment.id);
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
    expect(
      card(page.container).querySelector<HTMLElement>("[data-environment-active]")?.dataset.environmentActive,
    ).toBe(mockTeamEnvironment.id);
    expect(heroTitle(page.container)).toBe(mockTeamEnvironment.name);
    expect(scrolled).toContain("network");

    // Switching deep-link while Settings is already open redirects straight to the newly picked unconfigured folder.
    await act(async () => {
      page.history.push("/settings/projects?focus=project__fresh-app-script");
    });
    await settle();
    await settle();
    expect(heroTitle(page.container)).toBe("fresh-app");
    expect(scrolled).toContain("script");

    // Editing and blurring creates the environment on demand and writes the patch.
    const textarea = document.querySelector<HTMLTextAreaElement>(".env-code textarea")!;
    await changeValue(textarea, "bun install\n");
    await act(async () => {
      textarea.dispatchEvent(new window.FocusEvent("focusout", { bubbles: true }));
    });
    await settle();
    expect(page.provider.cloudEnvironments.calls).toContainEqual({
      method: "cloud.environment.create",
      params: { environment: { name: "fresh-app", setup_script: null } },
    });
    expect(page.provider.cloudEnvironments.calls).toContainEqual({
      method: "cloud.environment.update",
      params: { id: "env_000000000000000000000003", patch: { setup_script: "bun install\n" } },
    });
    page.unmount();
  } finally {
    window.HTMLElement.prototype.scrollIntoView = origScroll;
  }
});

test("Add project… picker lists unconfigured local projects, preserves GitHub/project icons, and links repo on create", async () => {
  const avatarDataUrl =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
  const page = await open((provider) => {
    provider.worktreeProjects = [
      {
        path: "/Users/you/src/cmux",
        name: "cmux",
        repository: { setup: "bun install" },
        files: [],
        repo: { root: "/Users/you/src/cmux", top: "/Users/you/src/cmux", name: "cmux", github: "manaflow-ai/cmux" },
      },
      {
        path: "/Users/you/src/cmux-wt",
        name: "cmux-wt",
        repository: { setup: "bun install" },
        files: [],
        repo: { root: "/Users/you/src/cmux", top: "/Users/you/src/cmux-wt", name: "cmux", github: "manaflow-ai/cmux" },
      },
      {
        path: "/Users/you/src/website",
        name: "website",
        repository: { setup: "npm ci" },
        files: [],
      },
    ];
    provider.worktreeIcons.set("/Users/you/src/cmux", { src: avatarDataUrl });
    provider.worktreeIcons.set("/Users/you/src/website", { glyph: "vite" });
  });

  // Search surfaces matching unconfigured projects (deduped by git repo) with preserved icons.
  const search = card(page.container).querySelector<HTMLInputElement>('[data-environments="search"]')!;
  await changeValue(search, "cmux");
  await settle();
  const matchingFolders = [...card(page.container).querySelectorAll<HTMLButtonElement>("[data-project-folder-row]")];
  expect(matchingFolders).toHaveLength(1);
  expect(matchingFolders[0]!.querySelector<HTMLImageElement>("img")?.getAttribute("src")).toBe(avatarDataUrl);

  // Clicking the folder creates the environment AND links its GitHub repo automatically.
  await click(matchingFolders[0]!);
  await settle();
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.create",
    params: { environment: { name: "cmux", setup_script: null } },
  });
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: { id: "env_000000000000000000000003", patch: { repo: "manaflow-ai/cmux" } },
  });
  expect(card(page.container).querySelector('[data-environments-view="detail"]')).not.toBeNull();
  expect(heroTitle(page.container)).toBe("cmux");
  expect(
    card(page.container).querySelector<HTMLImageElement>(".project-setup-hero-icon img")?.getAttribute("src"),
  ).toBe(avatarDataUrl);
  page.unmount();
});

test("a local project detail exposes its saved worktree setup beside Cloud environment variables", async () => {
  const page = await open((provider) => {
    provider.worktreeProjects = [
      {
        path: "/Users/you/src/web",
        name: "web",
        repository: { setup: "bun install", run: "bun dev", include: [".env"] },
        saved: { setup: "pnpm install", include: ["config/local.json"] },
        files: [".cmux/worktree.toml"],
      },
    ];
  });

  await click(envRow(page.container, mockTeamEnvironment.id));
  await settle();

  const local = card(page.container).querySelector<HTMLElement>('[data-card="worktreeSetup"]')!;
  expect(local).not.toBeNull();
  expect(local.querySelector<HTMLTextAreaElement>('[data-worktree-field="setup"] textarea')!.value).toBe(
    "pnpm install",
  );
  expect(local.querySelector<HTMLTextAreaElement>('[data-worktree-field="include"] textarea')!.value).toBe(
    "config/local.json",
  );
  expect(card(page.container).querySelector('[data-project-setup-part="variables"]')).not.toBeNull();
  expect(card(page.container).querySelector('[data-project-setup-key="NODE_ENV"]')).not.toBeNull();

  await changeValue(
    local.querySelector<HTMLTextAreaElement>('[data-worktree-field="run"] textarea')!,
    "bun dev --watch",
  );
  await click(local.querySelector<HTMLButtonElement>('[data-worktree="save"]')!);
  await settle();
  expect(ops(page.provider, "cmux.settings.worktree.save")).toEqual([
    {
      path: "/Users/you/src/web",
      worktree: { setup: "pnpm install", run: "bun dev --watch", include: ["config/local.json"] },
    },
  ]);

  await click(local.querySelector<HTMLButtonElement>('[data-worktree="clear"]')!);
  await settle();
  expect(ops(page.provider, "cmux.settings.worktree.save")).toEqual([
    {
      path: "/Users/you/src/web",
      worktree: { setup: "pnpm install", run: "bun dev --watch", include: ["config/local.json"] },
    },
    { path: "/Users/you/src/web", worktree: null },
  ]);
  expect(local.querySelector<HTMLTextAreaElement>('[data-worktree-field="setup"] textarea')!.value).toBe("");
  expect(local.querySelector<HTMLTextAreaElement>('[data-worktree-field="include"] textarea')!.value).toBe("");
  expect(local.querySelector('[data-worktree="clear"]')).toBeNull();
  page.unmount();
});

test("a repo-linked environment does not attach a same-name project from another GitHub owner", async () => {
  const page = await open((provider) => {
    provider.cloudEnvironments.environments = [
      { ...mockTeamEnvironment, repo: "acme/web" },
      mockDefaultEnvironment,
    ];
    provider.worktreeProjects = [
      {
        path: "/Users/you/src/web",
        name: "web",
        repository: { setup: "bun install" },
        saved: { setup: "pnpm install" },
        files: [".cmux/worktree.toml"],
        repo: { root: "/Users/you/src/web", top: "/Users/you/src/web", name: "web", github: "other/web" },
      },
    ];
  });

  await click(envRow(page.container, mockTeamEnvironment.id));
  await settle();
  expect(card(page.container).querySelector('[data-project-setup-part="local"]')).toBeNull();
  expect(card(page.container).querySelector('[data-card="worktreeSetup"]')).toBeNull();
  page.unmount();
});

test("search bar renders immediately during loading to prevent layout shift", async () => {
  let resolveList: (value: unknown) => void = () => {};
  const page = await renderPage({
    path: "/settings/projects",
    setup: (provider) => {
      const origRun = provider.cloudEnvironments.run.bind(provider.cloudEnvironments);
      provider.cloudEnvironments.run = (call) => {
        if (call.method === "cloud.environment.list") {
          return new Promise((resolve) => {
            resolveList = resolve;
          });
        }
        return origRun(call);
      };
    },
  });
  await settle();
  expect(card(page.container).querySelector('[data-environments="search"]')).not.toBeNull();
  expect(card(page.container).textContent).toContain("Loading environments…");
  await act(async () => {
    resolveList([mockDefaultEnvironment]);
  });
  await settle();
  expect(card(page.container).querySelector('[data-environments="search"]')).not.toBeNull();
  page.unmount();
});

test("Add project… popover searches connected GitHub repos and folders, opens native folder picker, and links GitHub App", async () => {
  const page = await open((provider) => {
    provider.worktreeGitHubConnected = true;
    provider.worktreeGitHubRepos = [
      { full_name: "manaflow-ai/docs", private: true, default_branch: "main" },
      { full_name: "manaflow-ai/cmux", private: false, default_branch: "main" },
    ];
    provider.pickedWorktreeFolder = {
      path: "/Users/you/src/picked-app",
      name: "picked-app",
      repo: {
        root: "/Users/you/src/picked-app",
        top: "/Users/you/src/picked-app",
        name: "picked-app",
        github: "manaflow-ai/picked-app",
      },
    };
    provider.accounts = {
      ...provider.accounts,
      github: {
        title: "GitHub",
        detail: "Connect GitHub",
        connect: "Connect",
        disconnect: "Disconnect",
        cancel: "Cancel",
        refresh: "Refresh",
        canConnect: true,
        busy: false,
        confirm: "Disconnect?",
        connections: [],
      },
    };
  });
  expect(card(page.container).querySelector('[data-menu="environments-add"]')).toBeNull();
  expect(card(page.container).querySelector('[data-environments="refresh"]')).toBeNull();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-menu="environments-add-row"]')!);
  await settle();

  // Top of popover: search bar, Add folder…, and Add GitHub repositories… (no duplicate Add project or folder…).
  const pickerSearch = document.querySelector<HTMLInputElement>('[data-environments-picker="search"]')!;
  expect(pickerSearch).not.toBeNull();
  expect(document.querySelector('[data-value="pick-folder"]')).not.toBeNull();
  expect(document.querySelector('[data-value="connect-github-app"]')).not.toBeNull();
  expect(document.querySelector('[data-value="add-custom-project"]')).toBeNull();

  // Search filters connected GitHub repos live inside the popover, and picking one creates & links it.
  await changeValue(pickerSearch, "docs");
  await settle();
  const docsRepo = document.querySelector<HTMLButtonElement>('[data-value="add-repo:manaflow-ai/docs"]')!;
  expect(docsRepo).not.toBeNull();
  await click(docsRepo);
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
  expect(heroTitle(page.container)).toBe("docs");
  expect(card(page.container).querySelector(".project-setup-hero")?.textContent).toContain("manaflow-ai/docs");

  // Back to list: Add folder… triggers the native macOS folder picker and creates/links the chosen folder.
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="back"]')!);
  await settle();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-menu="environments-add-row"]')!);
  await settle();
  await click(document.querySelector<HTMLButtonElement>('[data-value="pick-folder"]')!);
  await settle();
  await settle();
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.create",
    params: { environment: { name: "picked-app", setup_script: null } },
  });
  expect(page.provider.cloudEnvironments.calls).toContainEqual({
    method: "cloud.environment.update",
    params: { id: "env_000000000000000000000004", patch: { repo: "manaflow-ai/picked-app" } },
  });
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
  expect(heroTitle(page.container)).toBe(mockTeamEnvironment.name);
  expect(document.querySelector<HTMLTextAreaElement>(".env-code textarea")!.value).toBe(
    mockTeamEnvironment.setup_script ?? "",
  );

  // Network secrets: `+ Add` appears directly below Key/Value rows and before the `Sent to ...` delivery routes.
  const secretsPart = document.querySelector<HTMLElement>('[data-project-setup-part="secrets"]')!;
  const secretRows = secretsPart.querySelector<HTMLElement>(".project-setup-kv-rows")!;
  const secretAdd = secretsPart.querySelector<HTMLButtonElement>(".env-add")!;
  const secretRoutes = secretsPart.querySelector<HTMLElement>(".project-setup-secret-routes")!;
  expect(secretRows.compareDocumentPosition(secretAdd) & Node.DOCUMENT_POSITION_FOLLOWING).not.toBe(0);
  expect(secretAdd.compareDocumentPosition(secretRoutes) & Node.DOCUMENT_POSITION_FOLLOWING).not.toBe(0);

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
  expect(card(page.container).querySelector('[data-menu="environments-add"]')).toBeNull();
  page.provider.cloudEnvironments.disabled = false;
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  expect(card(page.container).querySelectorAll("[data-environment-row]")).toHaveLength(1);
  page.unmount();
});

test("a failed read says so, and Refresh reads again", async () => {
  let fail = true;
  const page = await open((provider) => {
    const fresh = provider.cloudEnvironments.run.bind(provider.cloudEnvironments);
    provider.cloudEnvironments.run = (call) => {
      if (fail && call.method === "cloud.environment.list") {
        throw Object.assign(new Error("down"), { code: "cloud_environment.unavailable" });
      }
      return fresh(call);
    };
  });
  expect(card(page.container).querySelector("[data-environments-error]")!.textContent).toContain(
    "Couldn't read your Cloud environments.",
  );
  fail = false;
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  expect(card(page.container).querySelector("[data-environments-error]")).toBeNull();
  expect(envRow(page.container, mockTeamEnvironment.id).textContent).toContain("web");
  page.unmount();
});

test("an older list reply that lands after a newer one does not overwrite it", async () => {
  let answerStale: (rows: unknown) => void = () => {};
  let reads = 0;
  const page = await open((provider) => {
    const fresh = provider.cloudEnvironments.run.bind(provider.cloudEnvironments);
    provider.cloudEnvironments.run = (call) => {
      if (call.method === "cloud.environment.list" && reads++ === 0)
        return new Promise((resolve) => {
          answerStale = resolve;
        });
      return fresh(call);
    };
  });
  // Navigating away and back starts a newer read; the stale first reply must not overwrite it.
  await act(async () => {
    page.history.push("/settings/general");
  });
  await settle();
  await act(async () => {
    page.history.push("/settings/projects");
  });
  await settle();
  await settle();
  expect(reads).toBe(2);
  expect(envRow(page.container, mockTeamEnvironment.id).textContent).toContain("web");
  await act(async () => {
    answerStale([]);
  });
  await settle();
  expect(card(page.container).querySelector("[data-environments-empty]")).toBeNull();
  expect(envRow(page.container, mockTeamEnvironment.id).textContent).toContain("web");
  page.unmount();
});
