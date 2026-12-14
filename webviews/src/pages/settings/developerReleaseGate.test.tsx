// Settings > Developer's API Tokens (Personal, Team, GitHub Actions and its workflow) and Keys stay out of release
// builds for now (cmux issue https://github.com/manaflow-ai/cmux/issues/83832): behind cmux Cloud's release gate
// (`cloudRelease`, #79237), the code kept. With the gate closed neither card draws, the page reads neither list, and
// no link opens them (`#/settings/keys`, `?focus=card.developerTokens`); with it open both draw as before.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import { setExperimentSwitches } from "../../experiments/switches";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, ops, settle } = await import("./testing");
const { routeCard, shownSection } = await import("./categories");
const { sectionReads } = await import("./sectionQueries");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  setExperimentSwitches({});
});
const gate = (open: boolean) => setExperimentSwitches({ cloudRelease: open });

const card = (page: Rendered, id: string) => page.container.querySelector(`[data-card="${id}"]`);
const shown = (page: Rendered) => page.container.querySelector("[data-section]")?.getAttribute("data-section");

async function settled(page: Rendered): Promise<void> {
  for (let turn = 0; turn < 20; turn += 1) await settle();
  void page;
}

test("with the gate closed, Settings > Developer draws neither API Tokens nor Keys and reads neither", async () => {
  gate(false);
  page = await renderPage({ path: "/settings/developer" });
  await settled(page);
  expect(shown(page)).toBe("developer");
  expect(card(page, "developerTokens")).toBeNull();
  expect(card(page, "keys")).toBeNull();
  expect(ops(page.provider, "cmux.settings.tokens.state").length).toBe(0);
  expect(ops(page.provider, "cmux.settings.keys.list").length).toBe(0);
});

test("with the gate closed, no link opens them", () => {
  gate(false);
  // The key request banner's `#/settings/keys` (KeyRequests.settingsRoute) and a card deep link.
  expect(shownSection("keys", false)).not.toBe("keys");
  expect(routeCard(undefined, "card.developerTokens", "developer")).toBeNull();
  expect(routeCard(undefined, "card.keys", "developer")).toBeNull();
  expect(routeCard("developerTokens", null, "developer")).toBeNull();
});

test("with the gate open, both draw as before", async () => {
  gate(true);
  page = await renderPage({ path: "/settings/developer" });
  await settled(page);
  expect(card(page, "developerTokens")).not.toBeNull();
  expect(card(page, "keys")).not.toBeNull();
  expect(shownSection("keys", false)).toBe("keys");
  expect(routeCard(undefined, "card.developerTokens", "developer")).toBe("developerTokens");
});

test("the section's preload reads follow the gate", () => {
  const store = { keys: () => Promise.resolve(null) } as unknown as Parameters<typeof sectionReads>[0];
  const keyReads = () =>
    sectionReads(store, "developer").filter((read) => read.options.queryKey.at(-1) === "keys").length;
  gate(true);
  expect(keyReads()).toBeGreaterThan(0);
  gate(false);
  expect(keyReads()).toBe(0);
});
