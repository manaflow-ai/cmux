// Settings > Accounts' GitHub card: one list, one row per GitHub identity. The App's installation and gh's
// login for the same account are one row (the host joins them by identity, GitHubConnections+Identities.swift;
// the mock does the same, mockProvider.ts withGitHubIdentities). Each row says what it grants, the one
// default is marked, each row has at most one primary button and a More menu, and adding is one
// Add GitHub Account… menu (GitHub CLI or the cmux GitHub App). Lawrence, msg 3790: signed out of cmux,
// the App way says to sign in to cmux first.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { GitHubConnectionState } from "./ops";
import { installDom } from "./testDom";
import { ACCOUNT_LISTS } from "../shared/signIn/galleryFixtures";
import type { ActiveSignIn } from "../shared/signIn/AccountSwitcher";
import { shouldShowGitHubSignIn } from "./components/GitHubAccountsCard";
import { githubIdentities } from "./components/githubIdentities";
import { mockGitHub } from "./mockProvider";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, click, addGitHubAccount, githubRowAction } = await import("./testing");

const github: GitHubConnectionState = {
  title: "GitHub",
  detail: "Sign in to cmux to connect GitHub.",
  busy: false,
  connect: "Connect GitHub",
  disconnect: "Disconnect",
  confirm: "Disconnect GitHub?",
  cancel: "Cancel",
  refresh: "Refresh",
  canConnect: false,
  connections: [],
  signIn: "Sign In",
};

const card = (container: ParentNode) => container.querySelector<HTMLElement>('[data-card="github-connection"]')!;
const menuItem = (value: string) => document.querySelector<HTMLElement>(`[role="menuitem"][data-value="${value}"]`);

test("one row per GitHub identity: the App and gh for the same login are one row, with both grants", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, ...mockGitHub.merged };
    },
  });
  const rows = [...card(page.container).querySelectorAll<HTMLElement>("[data-github-identity]")];
  expect(rows.map((row) => row.dataset.githubIdentity)).toEqual([
    "github.com/octocat",
    "github.com/octo-work",
    "github.com/octo-org",
  ]);
  const octocat = rows[0]!;
  expect(octocat.dataset.signInAccount).toBe("github:octocat");
  expect(octocat.dataset.githubConnection).toBe("conn-1");
  expect(octocat.querySelector("[data-github-grants]")?.textContent).toBe("GitHub CLI · GitHub App: Connected");
  // One default, marked once.
  expect(card(page.container).querySelectorAll("[data-sign-in-default]")).toHaveLength(1);
  expect(octocat.querySelector("[data-sign-in-default]")).not.toBeNull();
  // At most one primary button per row: the default has none, the other gh login has Use.
  expect(octocat.querySelectorAll(".accounts-buttons > .ui-btn:not(.accounts-more)")).toHaveLength(0);
  expect(rows[1]!.querySelector('[data-sign-in-row-action="use"]')).not.toBeNull();
  // The App-only org says only what it has.
  expect(rows[2]!.querySelector("[data-github-grants]")?.textContent).toBe("GitHub App: Connected");
  expect(rows[2]!.dataset.signInAccount).toBeUndefined();
  // No separate Connect GitHub or GitHub CLI rows any more.
  expect(card(page.container).querySelector("[data-github-app]")).toBeNull();
  expect(card(page.container).querySelector('[data-github-action="cli-sign-in"]')).toBeNull();
  expect(card(page.container).querySelectorAll('[data-sign-in-add="github"]')).toHaveLength(1);
  page.unmount();
});

test("Add GitHub Account… offers the GitHub CLI and the cmux GitHub App; signed out of cmux, the App way waits for it", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, github };
    },
  });
  expect(card(page.container).querySelector("[data-github-empty]")).not.toBeNull();
  await click(card(page.container).querySelector('[data-menu="github-add"]')!);
  expect(menuItem("cli")).not.toBeNull();
  expect(
    menuItem("app")?.hasAttribute("data-disabled") || menuItem("app")?.getAttribute("aria-disabled") === "true",
  ).toBe(true);
  expect(menuItem("app")?.textContent).toContain("Sign in to cmux to connect GitHub.");
  page.unmount();

  const signedIn = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, github: { ...github, signIn: null, canConnect: true } };
    },
  });
  await addGitHubAccount(signedIn.container, "app");
  expect(signedIn.provider.accountRuns.at(-1)).toEqual({ action: "githubConnect" });
  signedIn.unmount();
});

test("the GitHub CLI way signs in inside the card, the code in the new row", async () => {
  let release!: () => void;
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        github: { ...github, signIn: null, canConnect: true, busy: true },
        signInAccounts: [...ACCOUNT_LISTS.oneEach],
      };
      provider.signInHold = new Promise<void>((resolve) => (release = resolve));
    },
  });
  expect(page.container.querySelector('[data-card="account-sign-in"]')).toBeNull();
  await addGitHubAccount(page.container, "cli");
  expect(page.provider.accountRuns.at(-1)).toMatchObject({ action: "signInFinish" });
  expect(page.container.querySelectorAll(".signin").length).toBe(1);
  expect(card(page.container).querySelector('[data-sign-in-account="github-2"] .signin')).not.toBeNull();
  release();
  await settle();
  page.unmount();
});

test("the GitHub CLI way falls back to a terminal on an older host", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, github: { ...github, signIn: null, canConnect: true } };
    },
  });
  await addGitHubAccount(page.container, "cli");
  expect(page.provider.harnessRuns.at(-1)).toEqual({ action: "accountAdd", family: "github", way: "new" });
  expect(page.container.querySelector(".signin")).toBeNull();
  page.unmount();
});

test("a GitHub challenge stays visible while its new row is delayed", async () => {
  const running: ActiveSignIn = {
    family: "github",
    account: "github-2",
    view: {
      state: "waiting",
      way: { kind: "code", code: "WDJB-MJHT" },
      copied: true,
      url: "https://github.com/login/device",
    },
  };
  const rows = ACCOUNT_LISTS.oneEach;
  expect(shouldShowGitHubSignIn(running, rows)).toBe(true);
  expect(shouldShowGitHubSignIn(running, [...rows, { ...rows[0]!, id: "github-2", family: "github" }])).toBe(false);
});

// #46018: a connected GitHub can be reconfigured (its installation's page on GitHub) and disconnected
// (after a confirm) from its row's More menu.
test("a connected identity's More menu reconfigures, and disconnects after a confirm", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, ...mockGitHub.appOnly };
    },
  });
  const row = () => card(page.container).querySelector<HTMLElement>('[data-github-connection="conn-1"]')!;
  await githubRowAction(row(), "reconfigure");
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "githubReconfigure", account: "conn-1" });
  await githubRowAction(row(), "disconnect");
  expect(row().textContent).toContain("Disconnect GitHub? Agents will lose access through this connection.");
  await act(async () => row().querySelector<HTMLButtonElement>('[data-github-action="confirm-disconnect"]')!.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "githubDisconnect", account: "conn-1" });
  page.unmount();
});

test("a gh-only identity can add the App from its menu; a signed-out gh login's one button is Sign In", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, ...mockGitHub.cliOnly };
    },
  });
  const octocat = card(page.container).querySelector<HTMLElement>('[data-sign-in-account="github:octocat"]')!;
  await githubRowAction(octocat, "installApp");
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "githubConnect" });
  const work = card(page.container).querySelector<HTMLElement>('[data-sign-in-account="github:octo-work"]')!;
  expect(work.textContent).toContain("Signed out");
  expect(work.querySelector('[data-sign-in-row-action="signIn"]')).not.toBeNull();
  expect(work.querySelector('[data-sign-in-row-action="use"]')).toBeNull();
  page.unmount();
});

test("an older host's two lists are drawn as listed, one row per entry", () => {
  const rows = githubIdentities(
    {
      ...github,
      connections: [{ id: "c1", account: "octocat", status: "Connected", permissions: [], canDisconnect: true }],
    },
    [{ id: "github:octocat", family: "github", name: "octocat", signedIn: true, default: true, builtin: false }],
  );
  expect(rows.map((row) => [row.login, Boolean(row.cli), Boolean(row.app)])).toEqual([
    ["octocat", true, false],
    ["octocat", false, true],
  ]);
  // The host's joined list wins when it sends one.
  expect(githubIdentities({ ...github, identities: [] }, [])).toEqual([]);
});
