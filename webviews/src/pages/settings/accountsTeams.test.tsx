// Settings > Accounts, Teams: one list where the checked row is the active team (picking another
// runs `selectTeam`), each team with your role, its details as an admin and as a member, and rename
// and delete as `team.*` gestures (the mock host answers like the app's AccountsTeamsModel over the
// cmux team API). No New Team and no Team agent keys card.
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click } = await import("./testing");

type Page = Awaited<ReturnType<typeof renderPage>>;
const group = (page: Page) => page.container.querySelector<HTMLElement>("[data-accounts-team-list]")!;
const team = (page: Page, id: string) => page.container.querySelector<HTMLElement>(`[data-team="${id}"]`);
const teamButton = (scope: ParentNode, id: string) =>
  scope.querySelector<HTMLButtonElement>(`[data-team-button="${id}"]`)!;
const pick = (page: Page, id: string) => team(page, id)!.querySelector<HTMLInputElement>('input[type="radio"]')!;
const checkedTeams = (page: Page) =>
  [...group(page).querySelectorAll<HTMLInputElement>('input[type="radio"]')]
    .filter((radio) => radio.checked)
    .map((radio) => radio.value);
const names = (page: Page) =>
  [...group(page).querySelectorAll<HTMLElement>("[data-team] .accounts-team-title")].map(
    (title) => title.firstChild?.textContent,
  );

test("one Teams list: each team with your role, the active one the checked radio, no separate Active Team menu", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  expect(group(page).querySelector(".group-title")?.textContent).toBe("Teams");
  expect(group(page).textContent).toContain("Cloud machines and phone access use this team.");
  expect(names(page)).toEqual(["Personal", "Acme"]);
  expect(team(page, "team-personal")!.querySelector("[data-team-role]")?.textContent).toBe("Admin");
  expect(team(page, "team-acme")!.querySelector("[data-team-role]")?.textContent).toBe("Member");
  expect(checkedTeams(page)).toEqual(["team-personal"]);
  const radios = group(page).querySelector<HTMLElement>('[role="radiogroup"]')!;
  expect(radios.getAttribute("aria-labelledby")).toBe(group(page).querySelector(".group-title")!.id);
  // One list: no Active Team pop-up menu, no New Team, no Team agent keys card.
  expect(page.container.querySelector(".ui-select-button")).toBeNull();
  expect(page.container.querySelectorAll("[data-accounts-team-list]").length).toBe(1);
  expect(page.container.querySelector('[data-team-button="team.new"]')).toBeNull();
  expect(page.container.querySelector('[data-team-form="create"]')).toBeNull();
  expect(page.container.querySelector('[data-card="team-agent-keys"]')).toBeNull();
  expect(page.container.textContent).not.toContain("Team agent keys");
  page.unmount();
});

test("the Teams list (the active-team choice) sits directly under the personal profile's Account card, before GitHub", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const accountCard = page.container.querySelector<HTMLElement>('[data-card="cmux-account"]')!;
  const githubCard = page.container.querySelector<HTMLElement>('[data-card="github-connection"]');
  expect(accountCard.nextElementSibling).toBe(group(page));
  if (githubCard) {
    expect(Boolean(group(page).compareDocumentPosition(githubCard) & window.Node.DOCUMENT_POSITION_FOLLOWING)).toBe(
      true,
    );
  }
  page.unmount();
});

test("picking another team runs selectTeam and moves the check", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  expect(pick(page, "team-acme").disabled).toBe(false);
  await click(pick(page, "team-acme"));
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "selectTeam", team: "team-acme" });
  expect(checkedTeams(page)).toEqual(["team-acme"]);
  page.unmount();
});

test("a managed device, a switch being saved, or a single team holds the pick; signed out shows no Teams", async () => {
  const managed = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        teams: { ...provider.accounts.teams!, disabled: true, note: "Your organization chose this device's team." },
      };
    },
  });
  expect(pick(managed, "team-acme").disabled).toBe(true);
  expect(group(managed).textContent).toContain("Your organization chose this device's team.");
  expect(checkedTeams(managed)).toEqual(["team-personal"]);
  managed.unmount();
  const single = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = {
        ...provider.accounts,
        teamList: null,
        teams: { ...provider.accounts.teams!, options: [{ id: "team-personal", name: "Personal", active: true }] },
      };
    },
  });
  expect(pick(single, "team-personal").checked).toBe(true);
  expect(pick(single, "team-personal").disabled).toBe(true);
  single.unmount();
});

test("an unknown role shows no role line instead of Role unknown", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => (provider.teams.rolesUnknown = true),
  });
  expect(team(page, "team-acme")!.querySelector("[data-team-role]")).toBeNull();
  expect(team(page, "team-acme")!.textContent).not.toContain("Role unknown");
  page.unmount();
});

test("an admin's details list members, pending invitations, Rename and Delete", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  const toggle = teamButton(team(page, "team-personal")!, "team.details");
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  await click(toggle);
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "team.details", team: "team-personal" });
  const detail = page.container.querySelector<HTMLElement>('[data-team-detail="team-personal"]')!;
  expect(teamButton(team(page, "team-personal")!, "team.details").textContent).toBe("Hide Details");
  expect(detail.querySelector(".accounts-facts")?.textContent).toContain("Your roleAdmin");
  expect(detail.querySelector("[data-team-member]")?.textContent).toContain("You");
  expect(detail.querySelector("[data-team-member] [data-member-avatar]")?.textContent).toBe("SU");
  expect(detail.querySelector("[data-team-invitations]")?.textContent).toContain("grace@example.com");
  expect(teamButton(detail, "team.rename")).not.toBeNull();
  expect(teamButton(detail, "team.delete").className).toContain("danger");
  expect(detail.querySelector("[data-team-read-only]")).toBeNull();
  page.unmount();
});

test("a member sees the team read-only, without invitations", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  await click(teamButton(team(page, "team-acme")!, "team.details"));
  const detail = page.container.querySelector<HTMLElement>('[data-team-detail="team-acme"]')!;
  expect(detail.querySelectorAll("[data-team-member]").length).toBe(2);
  // Each member: picture or initials, name, email and role.
  const ada = detail.querySelector<HTMLElement>('[data-team-member="user-ada"]')!;
  expect(ada.querySelector('[data-member-avatar="initials"]')?.textContent).toBe("AL");
  expect(ada.textContent).toContain("Ada Lovelace");
  expect(ada.textContent).toContain("ada@example.com");
  expect(ada.querySelector(".accounts-team-role")?.textContent).toBe("Admin");
  expect(detail.querySelector("[data-team-invitations]")).toBeNull();
  expect(detail.querySelector('[data-team-button="team.rename"]')).toBeNull();
  expect(detail.querySelector('[data-team-button="team.delete"]')).toBeNull();
  expect(detail.querySelector("[data-team-read-only]")?.textContent).toBe(
    "Only team admins can rename or delete this team.",
  );
  page.unmount();
});

test("rename starts at the current name, refuses a blank one, and renames the team everywhere", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  await click(teamButton(team(page, "team-personal")!, "team.details"));
  await click(teamButton(team(page, "team-personal")!, "team.rename"));
  const form = () => team(page, "team-personal")!.querySelector<HTMLElement>('[data-team-form="rename"]')!;
  const field = () => form().querySelector<HTMLInputElement>("input")!;
  expect(field().value).toBe("Personal");
  expect(field().maxLength).toBe(64);
  await changeValue(field(), "   ");
  expect(teamButton(form(), "team.submit").disabled).toBe(true);
  await changeValue(field(), "Research");
  await click(teamButton(form(), "team.submit"));
  expect(page.provider.accountRuns.at(-1)).toEqual({
    action: "team.saveName",
    team: "team-personal",
    name: "Research",
  });
  expect(names(page)).toEqual(["Research", "Acme"]);
  expect(team(page, "team-personal")!.querySelector('[data-team-form="rename"]')).toBeNull();
  expect(group(page).querySelector("[data-team-notice]")?.textContent).toBe("Renamed the team to “Research”.");
  expect(pick(page, "team-personal").checked).toBe(true);
  page.unmount();
});

test("delete asks first, naming the team; cancel keeps it and confirm moves you to another team", async () => {
  const page = await renderPage({ path: "/settings/accounts" });
  await click(teamButton(team(page, "team-personal")!, "team.details"));
  await click(teamButton(team(page, "team-personal")!, "team.delete"));
  const confirm = () => page.container.querySelector<HTMLElement>('[data-team-confirm="team-personal"]');
  expect(confirm()?.textContent).toContain("Delete “Personal”?");
  await click(teamButton(confirm()!, "team.cancel"));
  expect(confirm()).toBeNull();
  expect(names(page)).toEqual(["Personal", "Acme"]);

  await click(teamButton(team(page, "team-personal")!, "team.delete"));
  await click(teamButton(confirm()!, "team.confirmDelete"));
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "team.confirmDelete", team: "team-personal" });
  expect(names(page)).toEqual(["Acme"]);
  expect(checkedTeams(page)).toEqual(["team-acme"]);
  expect(group(page).querySelector("[data-team-notice]")?.textContent).toBe(
    "Deleted “Personal”. “Acme” is now your active team.",
  );
  page.unmount();
});

test("a subscription blocks delete with a clear message and keeps the team", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.teams.teams = provider.teams.teams.map((entry) => ({
        ...entry,
        subscribed: entry.id === "team-personal",
      }));
    },
  });
  await click(teamButton(team(page, "team-personal")!, "team.details"));
  await click(teamButton(team(page, "team-personal")!, "team.delete"));
  const confirm = page.container.querySelector<HTMLElement>('[data-team-confirm="team-personal"]')!;
  await click(teamButton(confirm, "team.confirmDelete"));
  const alert = page.container.querySelector<HTMLElement>('[data-team-confirm="team-personal"] [role="alert"]');
  expect(alert?.textContent).toBe("This team has an active subscription. Cancel it in Billing, then delete the team.");
  expect(names(page)).toEqual(["Personal", "Acme"]);
  page.unmount();
});

test("signed out shows no Teams group", async () => {
  const signedOut = await renderPage({
    path: "/settings/accounts",
    setup: (provider) => {
      provider.accounts = { ...provider.accounts, teams: null, teamList: null };
    },
  });
  expect(signedOut.container.querySelector("[data-accounts-team-list]")).toBeNull();
  signedOut.unmount();
});

test("an invitation to you joins the team on Join Team and makes it active", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) =>
      (provider.teams.received = [
        { id: "inv-1", teamId: "team-research", team: "Research", invitedBy: "Ada", email: "you@example.com" },
      ]),
  });
  const received = page.container.querySelector<HTMLElement>("[data-team-received]")!;
  expect(received.querySelector(".row-title")?.textContent).toBe("Invitations to You");
  const row = received.querySelector<HTMLElement>('[data-team-received-invitation="inv-1"]')!;
  expect(row.textContent).toContain("Ada invited you as Member, sent to you@example.com");
  await click(teamButton(row, "team.accept"));
  expect(page.provider.accountRuns.at(-1)).toEqual({ action: "team.accept", team: "inv-1" });
  await settle();
  expect(page.container.querySelector("[data-team-received]")).toBeNull();
  expect(names(page)).toEqual(["Personal", "Acme", "Research"]);
  expect(pick(page, "team-research").checked).toBe(true);
  page.unmount();
});

test("Decline removes the invitation and joins nothing", async () => {
  const page = await renderPage({
    path: "/settings/accounts",
    setup: (provider) =>
      (provider.teams.received = [
        { id: "inv-1", teamId: "team-research", team: "Research", invitedBy: null, email: "you@example.com" },
      ]),
  });
  const row = page.container.querySelector<HTMLElement>('[data-team-received-invitation="inv-1"]')!;
  expect(row.textContent).toContain("As Member, sent to you@example.com");
  await click(teamButton(row, "team.decline"));
  await settle();
  expect(page.container.querySelector("[data-team-received]")).toBeNull();
  expect(names(page)).toEqual(["Personal", "Acme"]);
  page.unmount();
});
