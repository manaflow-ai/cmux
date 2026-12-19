// Reduced GitHub controls in Settings > Cloud & Settings > Accounts:
// - Settings > Cloud > GitHub shows 2 aligned rows: GitHub App + Proxy local GitHub login.
// - `cloud.useMyGitHubLogin` stays synchronized with `cloud.githubAuthMode` (and `cloud.githubAuthMode`
//   stays synced when focused via search/deep link and respects org/MDM policy locks).
// - Settings > Accounts > GitHub labels GitHub App and GitHub CLI methods and summarizes Cloud access.
import { act } from "react";
import { afterAll, afterEach, describe, expect, test } from "bun:test";
import type { GitHubConnectionState } from "./ops";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { ACCOUNT_LISTS } from "../shared/signIn/galleryFixtures";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, githubRowAction, ops, renderPage, rowElement, settle } = await import("./testing");
const { sectionReads } = await import("./sectionQueries");
const { settingsKeys } = await import("./queries");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const baseGitHub: GitHubConnectionState = {
  title: "GitHub",
  detail: "Install the cmux GitHub App for repo-scoped Cloud access.",
  busy: false,
  connect: "Connect GitHub",
  disconnect: "Disconnect",
  reconfigure: "Configure",
  confirm: "Disconnect GitHub?",
  cancel: "Cancel",
  refresh: "Refresh",
  canConnect: true,
  connections: [],
  signIn: null,
};

const connectedGitHub: GitHubConnectionState = {
  ...baseGitHub,
  detail: "Connected",
  connections: [
    {
      id: "inst-1",
      account: "manaflow-ai",
      status: "Connected",
      permissions: ["Contents", "Pull requests"],
      canDisconnect: true,
      canReconfigure: true,
    },
  ],
};

describe("Settings > Cloud GitHub controls", () => {
  test("renders unified GitHub card with GitHub App and Proxy local GitHub login", async () => {
    page = await renderPage({
      path: "/settings/cloud",
      setup: (provider) => {
        provider.accounts = {
          ...provider.accounts,
          github: baseGitHub,
          signInAccounts: [...ACCOUNT_LISTS.oneEach],
        };
      },
    });

    const card = page.container.querySelector<HTMLElement>('[data-card="github-connection"]');
    expect(card).not.toBeNull();
    expect(card!.querySelector(".group-title")?.textContent).toBe("GitHub");
    expect(page.container.querySelector('[data-group="cloud.cloud-workspaces"]')).toBeNull();
    expect(card!.querySelector("[data-github-cloud-summary]")).toBeNull();

    // Unified layout: GitHub App + single Proxy local GitHub login toggle, no redundant dropdown or duplicate card.
    expect(page.container.querySelectorAll('[data-row-key="cloud.githubAuthMode"]').length).toBe(0);
    expect(card!.querySelectorAll("[data-github-app]").length).toBe(1);
    expect(page.container.querySelectorAll('[data-row-key="cloud.useMyGitHubLogin"]').length).toBe(1);

    // Local `gh` account name is shown cleanly in the summary line (no cramped title badge).
    const loginRow = rowElement(page.container, "cloud.useMyGitHubLogin");
    expect(loginRow.querySelector(".row-title")?.textContent).toBe("Proxy local GitHub login");
    expect(loginRow.querySelector(".row-help")?.textContent).toMatch(/Use @.+ via this Mac while cmux is open\./);
  });

  test("deep-linked cloud.githubAuthMode still synchronizes cloud.useMyGitHubLogin", async () => {
    page = await renderPage({
      path: "/settings/cloud?focus=cloud.githubAuthMode",
      mock: {
        values: {
          "cloud.githubAuthMode": "unset",
          "cloud.useMyGitHubLogin": false,
        },
      },
    });

    const modeSelect = rowElement(page.container, "cloud.githubAuthMode").querySelector<HTMLSelectElement>("select")!;

    await changeValue(modeSelect, "local");
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "cloud.githubAuthMode", value: "local" },
      { key: "cloud.useMyGitHubLogin", value: true },
    ]);

    await changeValue(modeSelect, "app");
    expect(ops(page.provider, "cmux.settings.set").slice(-2)).toEqual([
      { key: "cloud.githubAuthMode", value: "app" },
      { key: "cloud.useMyGitHubLogin", value: false },
    ]);

    await changeValue(modeSelect, "local");
    await changeValue(modeSelect, "none");
    expect(ops(page.provider, "cmux.settings.set").slice(-2)).toEqual([
      { key: "cloud.githubAuthMode", value: "none" },
      { key: "cloud.useMyGitHubLogin", value: false },
    ]);
  });

  test("toggling cloud.useMyGitHubLogin synchronizes cloud.githubAuthMode", async () => {
    page = await renderPage({
      path: "/settings/cloud",
      mock: {
        values: {
          "cloud.githubAuthMode": "unset",
          "cloud.useMyGitHubLogin": false,
        },
      },
      setup: (provider) => {
        provider.accounts = { ...provider.accounts, github: baseGitHub };
      },
    });

    const loginSwitch = () =>
      rowElement(page!.container, "cloud.useMyGitHubLogin").querySelector<HTMLButtonElement>('[role="switch"]')!;

    await click(loginSwitch());
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "cloud.useMyGitHubLogin", value: true },
      { key: "cloud.githubAuthMode", value: "local" },
    ]);

    await click(loginSwitch());
    expect(ops(page.provider, "cmux.settings.set").slice(-2)).toEqual([
      { key: "cloud.useMyGitHubLogin", value: false },
      { key: "cloud.githubAuthMode", value: "none" },
    ]);
    page.unmount();

    // Connected App: turning ON while mode is "app" keeps "app" (fallback); turning OFF from "local" switches to "app".
    page = await renderPage({
      path: "/settings/cloud",
      mock: {
        values: {
          "cloud.githubAuthMode": "app",
          "cloud.useMyGitHubLogin": false,
        },
      },
      setup: (provider) => {
        provider.accounts = { ...provider.accounts, github: connectedGitHub };
      },
    });

    await click(loginSwitch());
    expect(ops(page.provider, "cmux.settings.set")).toEqual([{ key: "cloud.useMyGitHubLogin", value: true }]);
    page.unmount();

    page = await renderPage({
      path: "/settings/cloud",
      mock: {
        values: {
          "cloud.githubAuthMode": "local",
          "cloud.useMyGitHubLogin": true,
        },
      },
      setup: (provider) => {
        provider.accounts = { ...provider.accounts, github: connectedGitHub };
      },
    });

    await click(loginSwitch());
    expect(ops(page.provider, "cmux.settings.set")).toEqual([
      { key: "cloud.useMyGitHubLogin", value: false },
      { key: "cloud.githubAuthMode", value: "app" },
    ]);
  });

  test("org/MDM lock disabling cloud.useMyGitHubLogin disables and blocks local mode", async () => {
    page = await renderPage({
      path: "/settings/cloud?focus=cloud.githubAuthMode",
      mock: {
        values: {
          "cloud.githubAuthMode": "app",
        },
        managed: {
          "cloud.useMyGitHubLogin": {
            value: false,
            source: "team",
            reason: "Disabled by team policy",
            team: "Acme Corp",
          },
        },
      },
    });

    const modeSelect = rowElement(page.container, "cloud.githubAuthMode").querySelector<HTMLSelectElement>("select")!;
    const localOption = modeSelect.querySelector<HTMLOptionElement>('option[value="local"]')!;
    expect(localOption.disabled).toBe(true);

    await changeValue(modeSelect, "local");
    expect(ops(page.provider, "cmux.settings.set")).toEqual([]);
  });

  test("Settings > Cloud GitHub App row handles disconnected, connected, and signed-out states", async () => {
    page = await renderPage({
      path: "/settings/cloud",
      setup: (provider) => {
        provider.accounts = { ...provider.accounts, github: baseGitHub };
      },
    });
    const connectBtn = page.container.querySelector<HTMLButtonElement>('[data-github-action="connect"]')!;
    expect(connectBtn.textContent).toContain("Connect GitHub");
    await act(async () => connectBtn.click());
    await settle();
    expect(page.provider.accountRuns.at(-1)).toEqual({ action: "githubConnect" });
    page.unmount();

    page = await renderPage({
      path: "/settings/cloud",
      setup: (provider) => {
        provider.accounts = { ...provider.accounts, github: connectedGitHub };
      },
    });
    const connRow = page.container.querySelector<HTMLElement>('[data-github-connection="inst-1"]')!;
    expect(connRow.textContent).toContain("manaflow-ai");
    // The identity's grants line names the App; Reconfigure is in the row's More menu.
    expect(connRow.querySelector("[data-github-grants]")?.textContent).toContain("GitHub App");
    await githubRowAction(connRow, "reconfigure");
    await settle();
    expect(page.provider.accountRuns.at(-1)).toEqual({ action: "githubReconfigure", account: "inst-1" });
    page.unmount();

    page = await renderPage({
      path: "/settings/cloud",
      setup: (provider) => {
        provider.accounts = {
          ...provider.accounts,
          github: { ...baseGitHub, canConnect: false, signIn: "Sign In", detail: "Sign in to cmux to connect GitHub." },
        };
      },
    });
    const signInBtn = page.container.querySelector<HTMLButtonElement>('[data-github-action="sign-in"]')!;
    expect(signInBtn.textContent).toBe("Sign In");
    await act(async () => signInBtn.click());
    await settle();
    expect(page.provider.accountRuns.at(-1)).toEqual({ action: "signIn" });
  });

  test("sectionReads preloads accounts for Settings > Cloud", async () => {
    page = await renderPage({ path: "/settings/cloud" });
    const reads = sectionReads(page.store, "cloud");
    expect(reads.some((read) => read.options.queryKey === settingsKeys.accounts)).toBe(true);
  });

  test("Settings > Cloud offers inline GitHub CLI sign-in when no local gh login is detected", async () => {
    page = await renderPage({
      path: "/settings/cloud",
      setup: (provider) => {
        provider.accounts = {
          ...provider.accounts,
          github: baseGitHub,
          signInAccounts: [],
        };
      },
    });

    const loginRow = rowElement(page.container, "cloud.useMyGitHubLogin");
    const cliBtn = loginRow.querySelector<HTMLButtonElement>('[data-cloud-github-action="cli-sign-in"]')!;
    expect(cliBtn.textContent).toBe("Sign in with GitHub CLI");
    await act(async () => cliBtn.click());
    await settle();
    expect(page.provider.accountRuns.some((run) => run.action === "signInStart" || run.action === "signInFinish")).toBe(
      true,
    );
  });

  test("Settings > Accounts GitHub card shows connected auth method badges and Cloud summary", async () => {
    page = await renderPage({
      path: "/settings/accounts",
      mock: {
        values: {
          "cloud.githubAuthMode": "app",
          "cloud.useMyGitHubLogin": false,
        },
      },
      setup: (provider) => {
        provider.accounts = {
          ...provider.accounts,
          github: connectedGitHub,
          signInAccounts: [...ACCOUNT_LISTS.oneEach],
        };
      },
    });

    const card = page.container.querySelector<HTMLElement>('[data-card="github-connection"]')!;
    // One row per identity; each says inline what it grants (the App, the GitHub CLI).
    const grants = [...card.querySelectorAll("[data-github-grants]")].map((node) => node.textContent ?? "");
    expect(grants.some((text) => text.includes("GitHub App"))).toBe(true);
    expect(grants.some((text) => text.includes("GitHub CLI"))).toBe(true);
    const summary = card.querySelector<HTMLElement>("[data-github-cloud-summary]")!;
    expect(summary.textContent).toContain("Cloud");
    expect(summary.textContent).toContain("GitHub App");

    const cloudBtn = summary.querySelector<HTMLButtonElement>('[data-github-action="cloud-settings"]')!;
    await act(async () => cloudBtn.click());
    await settle();
    expect(page.history.location.pathname).toBe("/settings/cloud");
    expect(page.history.location.search).toContain("cloud.useMyGitHubLogin");
    expect(page.container.querySelectorAll('[data-row-key="cloud.useMyGitHubLogin"]').length).toBe(1);
  });

  test("deduplicates duplicate GitHub App installation rows and cleans up redundant GitHub CLI copy", async () => {
    const duplicateGitHub: GitHubConnectionState = {
      ...baseGitHub,
      detail: "Connected",
      cliSignIn: "Use GitHub CLI",
      cliSignInDetail: "Optional personal login for gh and git.",
      connections: [
        {
          id: "conn_1",
          account: "austinywang",
          accountKey: "github:installation:185972505",
          status: "Connected",
          permissions: ["contents:write", "pull_requests:write"],
          canDisconnect: true,
          canReconfigure: true,
        },
        {
          id: "conn_2",
          account: "austinywang",
          accountKey: "github:installation:185972505",
          status: "Connected",
          permissions: ["contents:write", "pull_requests:write"],
          canDisconnect: true,
          canReconfigure: true,
        },
        // Older host without accountKey: two identical active rows for the same org also collapse cleanly.
        {
          id: "conn_3",
          account: "manaflow-ai",
          status: "Connected",
          permissions: ["contents:write"],
          canDisconnect: true,
          canReconfigure: true,
        },
        {
          id: "conn_4",
          account: "manaflow-ai",
          status: "Connected",
          permissions: ["contents:write"],
          canDisconnect: true,
          canReconfigure: true,
        },
      ],
    };

    page = await renderPage({
      path: "/settings/accounts",
      setup: (provider) => {
        provider.accounts = {
          ...provider.accounts,
          github: duplicateGitHub,
          signInAccounts: [...ACCOUNT_LISTS.oneEach],
        };
      },
    });

    const card = page.container.querySelector<HTMLElement>('[data-card="github-connection"]')!;
    const appRows = [...card.querySelectorAll<HTMLElement>("[data-github-connection]")];
    expect(appRows.map((row) => row.dataset.githubConnection)).toEqual(["conn_2", "conn_4"]);

    // The signed-in GitHub CLI login is its own identity row, listed once, and says what it grants.
    const cliRow = card.querySelector<HTMLElement>('[data-sign-in-account="github-1"]')!;
    expect(cliRow.querySelector("[data-github-grants]")?.textContent).toBe("GitHub CLI");
    expect(card.querySelectorAll('[data-sign-in-account="github-1"]').length).toBe(1);
  });
});

test("Cloud shows why the GitHub App is unavailable without offering an unusable install action", async () => {
  const detail = "The GitHub App is not configured on this deployment.";
  page = await renderPage({
    path: "/settings/cloud",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        github: { ...baseGitHub, canConnect: false, detail },
      };
    },
  });
  const row = page.container.querySelector("[data-github-app]");
  expect(row?.textContent).toContain(detail);
  expect(row?.querySelector("button")).toBeNull();
});
