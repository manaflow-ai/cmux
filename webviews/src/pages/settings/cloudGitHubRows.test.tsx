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
const { changeValue, click, ops, renderPage, rowElement, settle } = await import("./testing");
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
    expect(connRow.querySelector('[data-github-method="app"]')?.textContent).toBe("GitHub App");
    const reconfigureBtn = connRow.querySelector<HTMLButtonElement>('[data-github-action="reconfigure"]')!;
    await act(async () => reconfigureBtn.click());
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
    expect(card.querySelector('[data-github-method="app"]')?.textContent).toBe("GitHub App");
    expect(card.querySelector('[data-github-method="cli"]')?.textContent).toBe("GitHub CLI");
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
});
