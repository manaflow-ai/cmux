// Settings > Accounts: cmux Account, unified GitHub card (App + CLI), and Teams.
// AI model provider groups (ChatGPT/Codex, Claude, Anthropic, Other Providers, Local Models)
// stay off the Accounts page.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { ACCOUNT_LISTS } from "../shared/signIn/galleryFixtures";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");

test("Accounts hides AI model provider groups and refreshes detection when it opens", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const text = page.container.textContent ?? "";
  expect(text).not.toContain("ChatGPT and Codex");
  expect(text).not.toContain("Other Providers");
  expect(text).not.toContain("OpenRouter");
  expect(text).not.toContain("Open in Window");
  expect(page.provider.accountRuns.map((run) => run.action)).toContain("refresh");
  page.unmount();
});

test("GitHub renders as a single unified card even when both GitHub App and GitHub CLI accounts exist", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        github: {
          title: "GitHub",
          detail: "Sign in to cmux to connect GitHub.",
          connect: "Connect GitHub",
          refresh: "Refresh",
          reconfigure: "Configure",
          disconnect: "Disconnect",
          cancel: "Cancel",
          confirm: "Disconnect GitHub?",
          signIn: "Sign In",
          signInBackend: "Signs in to cmux.com",
          cliSignIn: "Use GitHub CLI",
          cliSignInDetail: "Optional personal login for gh and git.",
          busy: false,
          canConnect: false,
          connections: [],
        },
        signInAccounts: [...ACCOUNT_LISTS.oneEach],
      };
    },
  });
  const githubCards = [...page.container.querySelectorAll(".group-title")].filter(
    (el) => el.textContent?.trim() === "GitHub",
  );
  expect(githubCards.length).toBe(1);
  const card = page.container.querySelector<HTMLElement>('[data-card="github-connection"]')!;
  // GitHub App stays hidden while signed out of cmux; CLI rows and Add CLI remain in the single GitHub card.
  expect(card.querySelector("[data-github-app]")).toBeNull();
  expect(card.textContent).toContain("GitHub CLI");
  expect(card.querySelector('[data-sign-in-account="github-1"]')).not.toBeNull();
  expect(card.querySelector("[data-sign-in-default]")).toBeNull();
  // Codex and Claude rows from signInAccounts do not appear on Accounts.
  expect(page.container.querySelector('[data-sign-in-account="codex-1"]')).toBeNull();
  expect(page.container.querySelector('[data-sign-in-account="claude-1"]')).toBeNull();
  page.unmount();
});

test("coming back to the Settings window asks the host to free rows a login left busy", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  await act(async () => window.dispatchEvent(new window.Event("focus")));
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "focus" });
  page.unmount();
  const runs = page.provider.accountRuns.length;
  window.dispatchEvent(new window.Event("focus"));
  expect(page.provider.accountRuns.length).toBe(runs);
});

test("cmux's row shows the signed-in account and Sign Out runs cmux.signOut", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(row().querySelector(".accounts-status")).toBeNull();
  expect(row().textContent).not.toContain("Signed in");
  expect(row().querySelector(".row-title")?.textContent).toBe("Sam Okafor");
  expect(row().textContent).toContain("sam@example.com");
  expect(row().querySelector('[data-account-avatar="initials"]')?.textContent).toBe("SO");
  expect(row().hasAttribute("data-signed-out")).toBe(false);
  expect(page.container.querySelector('[data-card="slack-connection"]')).toBeNull();
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signOut"]')!.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.signOut" });
  expect(row().hasAttribute("data-signed-out")).toBe(true);
  expect(row().querySelector(".accounts-status")).toBeNull();
  expect(row().querySelector(".row-title")?.textContent).toBe("Not signed in");
  expect(row().querySelector(".row-help")).toBeNull();
  expect(row().querySelector('[data-account-avatar="placeholder"]')).not.toBeNull();
  expect(row().querySelector('[data-account-button="cmux.signIn"]')).not.toBeNull();
  page.unmount();
});

test("cmux's row shows the signed-in user's name and circular profile picture, falling back to initials", async () => {
  const avatarDataURL =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: {
          ...provider.accounts.cmux,
          name: "Austin Wang",
          detail: "austin@manaflow.ai",
          avatar: avatarDataURL,
          initials: "AW",
        },
      };
    },
  });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(row().querySelector(".row-title")?.textContent).toBe("Austin Wang");
  expect(row().querySelector(".row-help")?.textContent).toBe("austin@manaflow.ai");
  const photo = row().querySelector<HTMLImageElement>('[data-account-avatar="photo"] img');
  expect(photo?.getAttribute("src")).toBe(avatarDataURL);
  // If decoding the image fails, fall back cleanly to the signed-in user's initials circle.
  await act(async () => photo!.dispatchEvent(new window.Event("error")));
  await settle();
  expect(row().querySelector('[data-account-avatar="photo"]')).toBeNull();
  expect(row().querySelector('[data-account-avatar="initials"]')?.textContent).toBe("AW");
  page.unmount();

  // Remote https URLs are ignored by the inline-only CSP guard and fall back to initials.
  const remote = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: {
          ...provider.accounts.cmux,
          name: "Austin Wang",
          detail: "austin@manaflow.ai",
          avatar: "https://example.com/austin.png",
          initials: "AW",
        },
      };
    },
  });
  const remoteRow = remote.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(remoteRow.querySelector("img")).toBeNull();
  expect(remoteRow.querySelector('[data-account-avatar="initials"]')?.textContent).toBe("AW");
  remote.unmount();
});

test("a cmux sign-in in progress shows one spinner, one status line, Open in Browser as a link and a plain Cancel", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signOut"]')!.click());
  await settle();
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signIn"]')!.click());
  await settle();
  expect(row().dataset.phase).toBe("signingIn");
  expect(row().querySelector(".row-title")?.textContent).toBe("Waiting for sign-in in your browser…");
  expect(row().hasAttribute("data-busy")).toBe(true);
  expect(row().querySelectorAll('[data-account-avatar="progress"]')).toHaveLength(1);
  expect(row().querySelector(".accounts-status")).toBeNull();
  // The host's "Finish signing in… If no page opened, choose Open in Browser." repeats the title and the button.
  expect(row().textContent).not.toContain("If no page opened");
  expect(row().querySelector(".row-help")).toBeNull();
  expect(row().querySelector(".accounts-body")).toBeNull();
  const open = row().querySelector<HTMLElement>('[data-account-button="cmux.continueInBrowser"]')!;
  expect(open.classList.contains("accounts-link-btn")).toBe(true);
  expect(open.dataset.variant).toBe("ghost");
  const cancel = row().querySelector<HTMLElement>('[data-account-button="cmux.cancelSignIn"]')!;
  expect(cancel.hasAttribute("data-danger")).toBe(false);
  expect(cancel.classList.contains("danger")).toBe(false);
  await act(async () => open.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.continueInBrowser" });
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.cancelSignIn"]')!.click());
  await settle();
  expect(row().hasAttribute("data-busy")).toBe(false);
  expect(row().dataset.phase).toBe("signedOut");
  expect(row().querySelector(".row-title")?.textContent).toBe("Not signed in");
  expect(row().querySelector('[data-account-button="cmux.signIn"]')).not.toBeNull();
  page.unmount();
});

test("Switch Account never shows the old account as the current one, and Cancel keeps it", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  const before = row().querySelector(".row-title")?.textContent ?? "";
  expect(before).not.toBe("");
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.switchAccount"]')!.click());
  await settle();
  expect(row().dataset.phase).toBe("switching");
  expect(row().querySelector(".row-title")?.textContent).toBe("Waiting for sign-in in your browser…");
  // No picture, initials or email standing as the current account beside the spinner.
  expect(row().querySelector('[data-account-avatar="photo"], [data-account-avatar="initials"]')).toBeNull();
  expect(row().querySelector('[data-account-avatar="progress"]')).not.toBeNull();
  const helps = [...row().querySelectorAll(".row-help")].map((node) => node.textContent);
  expect(helps).toEqual([`You stay signed in as ${before} until you finish.`]);
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.cancelSignIn"]')!.click());
  await settle();
  expect(row().dataset.phase).toBe("signedIn");
  expect(row().querySelector(".row-title")?.textContent).toBe(before);
  page.unmount();
});

test("cmux's row keeps one text column in every state: no truncation, error under the identity", async () => {
  const long = "samuel.okafor.longname@example-company.com";
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: { ...provider.accounts.cmux, detail: long, error: "Sign-in did not finish. Try again." },
      };
    },
  });
  const row = page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(row.dataset.phase).toBe("signedIn");
  const label = row.querySelector(".accounts-cmux-label")!;
  expect([...label.querySelectorAll(".row-help")].map((node) => node.textContent)).toContain(long);
  expect(label.querySelector('.row-error[role="alert"]')?.textContent).toBe("Sign-in did not finish. Try again.");
  // Everything the row says sits in the one label column, none in a second body under the buttons.
  expect(row.querySelector(".accounts-body")).toBeNull();
  expect(row.querySelectorAll(".row-main > .accounts-cmux-mark")).toHaveLength(1);
  page.unmount();
});

test("cmux's row promotes email to title when signed in without a display name", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: {
          ...provider.accounts.cmux,
          name: null,
          detail: "austin@manaflow.ai",
          avatar: null,
          initials: "A",
        },
      };
    },
  });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(row().hasAttribute("data-signed-out")).toBe(false);
  expect(row().querySelector(".row-title")?.textContent).toBe("austin@manaflow.ai");
  expect(row().querySelector(".row-help")).toBeNull();
  expect(row().querySelector('[data-account-avatar="initials"]')?.textContent).toBe("A");
  page.unmount();
});
