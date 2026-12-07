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

test("the active team is one menu row; choosing another team runs selectTeam and moves the check", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const section = () => page.container.querySelector<HTMLElement>("[data-accounts-teams]")!;
  const button = () => section().querySelector<HTMLButtonElement>(".ui-select-button")!;
  const native = () => section().querySelector<HTMLSelectElement>("select.ui-select-native")!;
  expect(section().querySelectorAll(".row").length).toBe(1);
  expect(section().querySelector(".row-title")?.textContent).toBe("Active Team");
  expect(section().querySelector('input[type="radio"]')).toBeNull();
  expect(button().textContent).toBe("Personal");
  expect(button().getAttribute("aria-haspopup")).toBe("menu");
  const [titleId, valueId] = button().getAttribute("aria-labelledby")!.split(" ");
  expect(titleId).toBe(section().querySelector(".row-title")!.id);
  expect(page.container.ownerDocument.getElementById(valueId!)?.textContent).toBe("Personal");
  expect(button().disabled).toBe(false);
  await act(async () => button().click());
  await settle();
  const items = [...document.querySelectorAll<HTMLElement>('[role="menuitemradio"]')];
  expect(items.map((item) => item.textContent?.replace("✓", "").trim())).toEqual(["Personal", "Acme"]);
  expect(items.map((item) => item.getAttribute("aria-checked"))).toEqual(["true", "false"]);
  await act(async () => items[1]!.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "selectTeam", team: "team-acme" });
  expect(button().textContent).toBe("Acme");
  expect(native().value).toBe("team-acme");
  page.unmount();
});

test("a managed device or a single team shows the menu disabled; signed out shows no team row", async () => {
  const managed = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        teams: { ...provider.accounts.teams!, disabled: true, note: "Your organization chose this device's team." },
      };
    },
  });
  const managedSection = managed.container.querySelector<HTMLElement>("[data-accounts-teams]")!;
  expect(managedSection.querySelector<HTMLButtonElement>(".ui-select-button")!.disabled).toBe(true);
  expect(managedSection.textContent).toContain("Your organization chose this device's team.");
  managed.unmount();
  const single = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        teams: { ...provider.accounts.teams!, options: [{ id: "team-personal", name: "Personal", active: true }] },
      };
    },
  });
  const only = single.container.querySelector<HTMLButtonElement>("[data-accounts-teams] .ui-select-button")!;
  expect(only.textContent).toBe("Personal");
  expect(only.disabled).toBe(true);
  single.unmount();
  const signedOut = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, teams: null };
    },
  });
  expect(signedOut.container.querySelector("[data-accounts-teams]")).toBeNull();
  signedOut.unmount();
});

test("cmux's row shows the signed-in account, its subscription badge, and Sign Out runs cmux.signOut", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(row().querySelector(".accounts-status")).toBeNull();
  expect(row().textContent).not.toContain("Signed in");
  expect(row().querySelector(".row-title")?.textContent).toBe("Sam Okafor");
  expect(row().textContent).toContain("sam@example.com");
  const badge = row().querySelector<HTMLElement>("[data-account-plan]")!;
  expect(badge.textContent).toBe("Pro");
  expect(badge.dataset.planTier).toBe("pro");
  expect(row().textContent).toContain("cmux NEXT Pro");
  // Billing renders on Settings > Accounts alongside the Account card.
  expect(page.container.querySelector('[data-card="billing"]')).not.toBeNull();
  expect(page.container.querySelector('[data-card="billing"] [data-billing-plan-name]')?.textContent).toBe(
    "cmux NEXT Pro",
  );
  expect(row().querySelector('[data-account-avatar="initials"]')?.textContent).toBe("SO");
  expect(row().hasAttribute("data-signed-out")).toBe(false);
  expect(page.container.querySelector('[data-card="slack-connection"]')).toBeNull();
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signOut"]')!.click());
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.signOut" });
  expect(row().hasAttribute("data-signed-out")).toBe(true);
  expect(row().querySelector(".accounts-status")).toBeNull();
  expect(row().querySelector("[data-account-plan]")).toBeNull();
  expect(row().querySelector(".row-title")?.textContent).toBe("Not signed in");
  expect(row().querySelector(".row-help")).toBeNull();
  expect(row().querySelector('[data-account-avatar="placeholder"]')).not.toBeNull();
  expect(row().querySelector('[data-account-button="cmux.signIn"]')).not.toBeNull();
  page.unmount();
});

test("cmux's row shows Free when signed in with no subscription and renders Plus and Max plans", async () => {
  const free = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: { ...provider.accounts.cmux, plan: undefined, planTier: undefined, planName: undefined },
      };
    },
  });
  const freeBadge = free.container.querySelector<HTMLElement>('[data-account="cmux"] [data-account-plan]')!;
  expect(freeBadge.textContent).toBe("Free");
  expect(freeBadge.dataset.planTier).toBe("free");
  expect(free.container.querySelector('[data-account="cmux"] .row-help')?.textContent).toBe("sam@example.com");
  free.unmount();

  const plus = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: { ...provider.accounts.cmux, plan: "Plus", planTier: "plus", planName: "cmux NEXT Plus" },
      };
    },
  });
  const plusBadge = plus.container.querySelector<HTMLElement>('[data-account="cmux"] [data-account-plan]')!;
  expect(plusBadge.textContent).toBe("Plus");
  expect(plusBadge.dataset.planTier).toBe("plus");
  expect(plus.container.querySelector('[data-account="cmux"] .row-help')?.textContent).toBe(
    "sam@example.com · cmux NEXT Plus",
  );
  plus.unmount();

  const max = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        cmux: { ...provider.accounts.cmux, plan: "Max", planTier: "max", planName: "cmux NEXT Max" },
      };
    },
  });
  const maxBadge = max.container.querySelector<HTMLElement>('[data-account="cmux"] [data-account-plan]')!;
  expect(maxBadge.textContent).toBe("Max");
  expect(maxBadge.dataset.planTier).toBe("max");
  max.unmount();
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
  expect(row().querySelector(".row-help")?.textContent).toBe("austin@manaflow.ai · cmux NEXT Pro");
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

test("a cmux sign-in in progress offers Open in Browser and Cancel", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const row = () => page.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signOut"]')!.click());
  await settle();
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.signIn"]')!.click());
  await settle();
  expect(row().querySelector(".row-title")?.textContent).toBe("Signing in…");
  expect(row().hasAttribute("data-busy")).toBe(true);
  expect(row().querySelector(".accounts-status")).toBeNull();
  expect(row().querySelector(".row-label .row-help")?.textContent).toBe("Finish signing in in your browser.");
  expect(row().querySelector(".accounts-body")).toBeNull();
  expect(row().querySelector('[data-account-button="cmux.cancelSignIn"]')?.hasAttribute("data-danger")).toBe(true);
  await act(async () =>
    row().querySelector<HTMLButtonElement>('[data-account-button="cmux.continueInBrowser"]')!.click(),
  );
  await settle();
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "cmux.continueInBrowser" });
  await act(async () => row().querySelector<HTMLButtonElement>('[data-account-button="cmux.cancelSignIn"]')!.click());
  await settle();
  expect(row().hasAttribute("data-busy")).toBe(false);
  expect(row().querySelector(".row-title")?.textContent).toBe("Not signed in");
  expect(row().querySelector('[data-account-button="cmux.signIn"]')).not.toBeNull();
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
  expect(row().querySelector(".row-help")?.textContent).toBe("cmux NEXT Pro");
  expect(row().querySelector('[data-account-avatar="initials"]')?.textContent).toBe("A");
  page.unmount();

  const freeNoName = await renderPage({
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
          plan: undefined,
          planTier: undefined,
          planName: undefined,
        },
      };
    },
  });
  const freeRow = freeNoName.container.querySelector<HTMLElement>('[data-account="cmux"]')!;
  expect(freeRow.querySelector(".row-title")?.textContent).toBe("austin@manaflow.ai");
  expect(freeRow.querySelector("[data-account-plan]")?.textContent).toBe("Free");
  expect(freeRow.querySelector(".row-help")).toBeNull();
  freeNoName.unmount();
});
