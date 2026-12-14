// Boots the Settings page (`cmux-page://cmux.settings/`). In the app the host installs the
// `cmuxPage` bridge (pageClient.ts); in the browser dev loop (vite.config.settings-page.mjs, or
// `?mock`) the in-memory mock provider stands in for the app.
// DESKTOP-FEEL (R139): the shared desktop layer loads first.
import "../shared/desktop";
import "../shared/transientMaterial";
import "../../ui/ui.css";
import { createPageClient, BridgePageClient, DEFER_MOUNT_NAME } from "../shared/pageClient";
import { mountSettingsPage } from "./mount";
import type { HarnessRow } from "./ops";
import "./page.css";
import "./tailwind.css";
import { installCatalog } from "./strings";

// The dev server has no locales/*.js: install the full table there. The production bundle drops
// this branch (NODE_ENV is defined as production), so the 21-locale table never ships inline.
if (process.env.NODE_ENV !== "production" && !globalThis.__cmuxStrings) {
  installCatalog((await import("./generated/strings.json")).default as Record<string, Record<string, string>>);
}

const search = new URLSearchParams(location.search);
const bridge = search.has("mock") ? null : createPageClient();
// The mock provider (and its fixtures) is a chunk of its own: the app's page never loads it.
const createMockClient = bridge ? null : (await import("./mockProvider")).createMockClient;
let mock = createMockClient?.().client;
// A first-user journey cell (`?mock&journey=HARNESS:STATE`, scripts/first-user-journey): Agents lists
// what the mock daemon's cell has, nothing else. Production drops this.
if (bridge === null && process.env.NODE_ENV !== "production" && search.has("journey")) {
  const { journeyCell, journeySettingsHarnesses } = await import("../../agent-session/acpmux/journeyFixture");
  const cell = journeyCell();
  if (cell && createMockClient) {
    const created = createMockClient();
    created.provider.harnesses = {
      loading: false,
      problem: null,
      harnesses: journeySettingsHarnesses(cell) as unknown as HarnessRow[],
      accounts: [],
    };
    mock = created.client;
  }
}
// A GitHub card state on the dev page (`?mock&github=merged|cliOnly|appOnly|empty`). Production drops this.
if (bridge === null && process.env.NODE_ENV !== "production" && search.has("github") && createMockClient) {
  const { mockGitHub } = await import("./mockProvider");
  const fixture = mockGitHub[search.get("github") as keyof typeof mockGitHub];
  if (fixture) {
    const created = createMockClient();
    created.provider.accounts = { ...created.provider.accounts, ...fixture };
    mock = created.client;
  }
}
// The dev server and tests can give the mock the app's timing (mockTiming.ts); production drops this.
if (mock && process.env.NODE_ENV !== "production") mock = (await import("./mockTiming")).withMockTiming(mock, search);
const mount = () => void mountSettingsPage(document.getElementById("root")!, bridge ?? mock!);
// A spare that mounts at its claim (PageSpareVariant.unmounted): the bundle is parsed, no React root yet.
if (bridge instanceof BridgePageClient && (globalThis as Record<string, unknown>)[DEFER_MOUNT_NAME] === true)
  bridge.whenClaimed(mount);
else mount();
