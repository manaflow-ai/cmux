import { expect, mock, test } from "bun:test";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";

// The sign-in provider's own page (`/handler/account-settings`) as installed, with our patch
// (patches/@hexclave%2Fnext): its menu items, without drawing the page.
const dist = `${import.meta.dirname}/../node_modules/@hexclave/next/dist/esm`;
type Item = { readonly id?: string; readonly type: string };
let items: readonly Item[] = [];
let teams: unknown[] = [];

const real = await import(`${dist}/index.js`) as Record<string, unknown>;
mock.module(`${dist}/index.js`, () => ({
  ...real,
  useUser: () => ({ id: "user-1", useTeams: () => teams, useBilling: () => ({}), listProducts: async () => [] }),
  useStackApp: () => ({ useProject: () => ({ config: { clientTeamCreationEnabled: false, allowUserApiKeys: true } }) }),
}));
mock.module(`${dist}/lib/translations.js`, () => ({ useTranslation: () => ({ t: (text: string) => text }) }));
mock.module(`${dist}/components/elements/maybe-full-page.js`, () => ({
  MaybeFullPage: (props: { children: unknown }) => props.children,
}));
mock.module(`${dist}/components/elements/sidebar-layout.js`, () => ({
  SidebarLayout: (props: { items: readonly Item[] }) => {
    items = props.items;
    return null;
  },
}));
const { AccountSettings } = await import(`${dist}/components-page/account-settings.js`) as {
  AccountSettings: (props: { fullPage?: boolean }) => null;
};

const team = (id: string, clientReadOnlyMetadata: unknown) => ({ id, displayName: id, clientReadOnlyMetadata });
const cloud = team("cloud", { cmuxVmPersonalTenant: true });

function menu(): string[] {
  renderToStaticMarkup(createElement(AccountSettings));
  return items.map((item) => item.id ?? item.type);
}

test("the provider's account page lists teams, but not the one behind a personal Cloud account", () => {
  teams = [cloud, team("work", null), team("other", { cmuxVmPersonalTenant: "true" })];
  const listed = menu();
  expect(listed.filter((id) => id.startsWith("team-"))).toEqual(["team-work", "team-other"]);
  // Everything else people do there stays.
  for (const id of ["profile", "auth", "notifications", "sessions", "api-keys", "settings"]) expect(listed).toContain(id);
});

test("somebody with only a personal Cloud account sees no Teams heading", () => {
  teams = [cloud];
  expect(menu()).not.toContain("divider");
});
