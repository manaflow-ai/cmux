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
const { shownSection } = await import("./categories");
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

async function settled(): Promise<void> {
  for (let turn = 0; turn < 20; turn += 1) await settle();
}

test("with the gate closed, Settings > Developer draws neither API Tokens nor Keys and reads neither", async () => {
  gate(false);
  page = await renderPage({ path: "/settings/developer" });
  await settled();
  expect(shown(page)).toBe("developer");
  expect(card(page, "developerTokens")).toBeNull();
  expect(card(page, "keys")).toBeNull();
  expect(ops(page.provider, "cmux.settings.tokens.state").length).toBe(0);
  expect(ops(page.provider, "cmux.settings.keys.list").length).toBe(0);
});

test("with the gate closed, no link opens them", async () => {
  gate(false);
  // The key request banner's route (KeyRequests.settingsRoute) opens the default page, not Keys.
  page = await renderPage({ path: "/settings/keys" });
  await settled();
  expect(shown(page)).not.toBe("keys");
  expect(card(page, "keys")).toBeNull();
  page.unmount();
  // A card deep link lands on Developer without the card.
  page = await renderPage({ path: "/settings/developer?focus=card.developerTokens" });
  await settled();
  expect(shown(page)).toBe("developer");
  expect(card(page, "developerTokens")).toBeNull();
  expect(card(page, "keys")).toBeNull();
});

test("with the gate open, both draw as before", async () => {
  gate(true);
  page = await renderPage({ path: "/settings/developer" });
  await settled();
  expect(card(page, "developerTokens")).not.toBeNull();
  expect(card(page, "keys")).not.toBeNull();
  expect(shownSection("keys", false)).toBe("keys");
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
