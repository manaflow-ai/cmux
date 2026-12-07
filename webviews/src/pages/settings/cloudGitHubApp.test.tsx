// Settings > Cloud > Cloud Workspaces (cmux#76200): Share GitHub login is off by default with its new words, and the
// cmux GitHub App's row sits right under it with where the App stands (not connected, or installed on which accounts)
// and the Accounts card's own gestures (Connect, Configure), over the same host state.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { GitHubConnectionState } from "./ops";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");
const { rowsByKey } = await import("./schema");

const github = (over: Partial<GitHubConnectionState> = {}): GitHubConnectionState => ({
  title: "GitHub",
  detail: "Connect the cmux GitHub App so Cloud machines can clone and push.",
  connect: "Connect GitHub",
  refresh: "Refresh",
  reconfigure: "Configure",
  disconnect: "Disconnect",
  cancel: "Cancel",
  confirm: "Disconnect GitHub?",
  busy: false,
  canConnect: true,
  connections: [],
  ...over,
});

async function openCloud(state: GitHubConnectionState | undefined) {
  return renderPage({
    path: "/settings/cloud",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, github: state };
    },
  });
}

const shareRow = (root: HTMLElement) => root.querySelector<HTMLElement>('[data-row-key="cloud.useMyGitHubLogin"]');
const appRow = (root: HTMLElement) => root.querySelector<HTMLElement>("[data-cloud-github-app]");

test("Proxy GitHub login is off by default and explains that tokens stay local", async () => {
  expect(rowsByKey.get("cloud.useMyGitHubLogin")?.default).toBe(false);
  const page = await openCloud(github());
  const row = shareRow(page.container);
  expect(row).not.toBeNull();
  expect(row!.textContent).toContain(
    "Proxy each Cloud chat's repo via this Mac's gh login; your token stays local.",
  );
  // Unset in the person's file: the page draws the schema's default, off.
  const toggle = row!.querySelector<HTMLElement>('[role="switch"]');
  if (toggle) expect(toggle.getAttribute("aria-checked")).toBe("false");
  page.unmount();
});

test("not connected: the GitHub App row is right under Share GitHub login, and Connect runs the App's connect", async () => {
  const page = await openCloud(github());
  const row = appRow(page.container)!;
  expect(row.dataset.cloudGithubApp).toBe("notConnected");
  // Opening Settings › Cloud reads the App's installations, as Accounts does when it opens.
  expect(page.provider.accountRuns.map((run) => run.action)).toContain("githubRefresh");
  // Drawn directly after the share row, in the same card.
  const rows = [...page.container.querySelectorAll<HTMLElement>("[data-row-key], [data-cloud-github-app]")];
  const share = rows.findIndex((node) => node.dataset.rowKey === "cloud.useMyGitHubLogin");
  expect(rows[share + 1]).toBe(row);
  expect(row.textContent).toContain("GitHub App");
  expect(row.textContent).toContain("Connect the cmux GitHub App");
  const connect = row.querySelector<HTMLButtonElement>('[data-github-action="connect"]')!;
  expect(connect.disabled).toBe(false);
  await act(async () => connect.click());
  await settle();
  expect(page.provider.accountRuns.map((run) => run.action)).toContain("githubConnect");
  page.unmount();
});

test("installed: the row names the accounts it is installed on, and Configure opens that installation", async () => {
  const page = await openCloud(
    github({
      connections: [
        { id: "inst-1", account: "acme", status: "Active", permissions: [], canDisconnect: true, canReconfigure: true },
        { id: "inst-2", account: "octocat", status: "Active", permissions: [], canDisconnect: true },
      ],
    }),
  );
  const row = appRow(page.container)!;
  expect(row.dataset.cloudGithubApp).toBe("installed");
  expect(row.textContent).toContain("acme · Active, octocat · Active");
  expect(row.querySelector('[data-github-action="connect"]')).toBeNull();
  await act(async () => row.querySelector<HTMLButtonElement>('[data-github-action="reconfigure"]')!.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toMatchObject({ action: "githubReconfigure", account: "inst-1" });
  page.unmount();
});

test("signed out of cmux: the row offers Sign In, not a Connect that would fail", async () => {
  const page = await openCloud(github({ signIn: "Sign In", canConnect: false }));
  const row = appRow(page.container)!;
  expect(row.dataset.cloudGithubApp).toBe("signedOut");
  expect(row.querySelector('[data-github-action="connect"]')).toBeNull();
  await act(async () => row.querySelector<HTMLButtonElement>('[data-github-action="sign-in"]')!.click());
  await settle();
  expect(page.provider.accountRuns.map((run) => run.action)).toContain("cmux.signIn");
  page.unmount();
});

test("an older host with no GitHub state draws no App row", async () => {
  const page = await openCloud(undefined);
  expect(shareRow(page.container)).not.toBeNull();
  expect(appRow(page.container)).toBeNull();
  page.unmount();
});
