// Settings > Chief > Look: how the Chief looks is one glass card: the pet's preview with Show Pet,
// the characters (every Chief surface wears the chosen one), and the chat's Bubble Style, which
// before stood alone below the pet as a one-row "Chief Chat" card, with the bubble colors every chat
// starts with (`home.bubbleColors.*`) under it, and Show the Feed in Chief (`home.feedInChief`), the
// chat's other row, so it never brings the one-row Chief Chat card back.
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { changeValue, fire, markedTexts, renderPage, settle } = await import("./testing");
const { CHIEF_PET_MASCOTS } = await import("./components/ChiefPetCard");

// The Look card's page is Chief, the home of its rows (Personalization, which drew it for a while,
// folded into Appearance): the card draws the chat rows (Bubble Style, its colors, Show the Feed), so
// Chief draws no Chief Chat card of its own.
const LOOK_PAGE = "/settings/chief";
const look = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="chief-pet"]')!;
const BUBBLE_COLORS = ["sent", "sentText", "received", "receivedText"].map((role) => `home.bubbleColors.${role}`);

test("Look is one glass card with the pet, the characters and Bubble Style", async () => {
  const page = await renderPage({ path: LOOK_PAGE });
  await settle();
  const card = look(page.container);
  expect(card.classList.contains("ui-glass")).toBe(true);
  expect(card.querySelector(".group-title")!.textContent).toBe("Look");
  expect(card.querySelector(".chief-pet-preview")).not.toBeNull();
  expect(card.querySelectorAll(".chief-pet-choice")).toHaveLength(CHIEF_PET_MASCOTS.length);
  expect(card.querySelector('[data-row-key="home.chiefBubbleStyle"]')).not.toBeNull();
  const colors = [...card.querySelectorAll('[data-row-key^="home.bubbleColors."]')].map((row) =>
    row.getAttribute("data-row-key"),
  );
  expect(colors).toEqual(BUBBLE_COLORS);
  page.unmount();
});

test("Bubble Style shows once, in Look: no Chief Chat card of its own", async () => {
  const page = await renderPage({ path: LOOK_PAGE });
  await settle();
  expect(page.container.querySelectorAll('[data-row-key="home.chiefBubbleStyle"]')).toHaveLength(1);
  expect(look(page.container).querySelector('[data-row-key="home.chiefBubbleStyle"]')).not.toBeNull();
  expect(page.container.querySelector('[data-group="settings.group.chiefChat"]')).toBeNull();
  page.unmount();
});

test("Show the Feed in Chief draws once, in Look, after the bubble colors", async () => {
  const page = await renderPage({ path: LOOK_PAGE });
  await settle();
  expect(page.container.querySelectorAll('[data-row-key="home.feedInChief"]')).toHaveLength(1);
  const rows = [...look(page.container).querySelectorAll(".rows [data-row-key]")].map((row) =>
    row.getAttribute("data-row-key"),
  );
  expect(rows).toEqual(["home.chiefBubbleStyle", ...BUBBLE_COLORS, "home.feedInChief"]);
  page.unmount();
});

test("search renders Show the Feed in Chief in the Look card", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, "Show the Feed");
  await settle();
  const result = page.container.querySelector<HTMLElement>('[data-search-results] [data-card="chief-pet"]');
  expect(result?.querySelector('[data-row-key="home.feedInChief"]')).not.toBeNull();
  expect(page.container.querySelector('[data-search-results] [data-group="settings.group.chiefChat"]')).toBeNull();
  page.unmount();
});

// A search result opens a row's home: Bubble Style's is Chief, where the Look card draws it.
test("a search result for Bubble Style lands on its row in Chief's Look card", async () => {
  const page = await renderPage({ path: "/settings/chief?focus=home.chiefBubbleStyle" });
  await settle();
  const row = page.container.querySelector<HTMLElement>(
    '[data-card="chief-pet"] [data-row-key="home.chiefBubbleStyle"]',
  )!;
  expect(row.contains(document.activeElement)).toBe(true);
  page.unmount();
});

test("search renders Bubble Style in the Look card", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, "Bubble Style");
  await settle();
  const result = page.container.querySelector<HTMLElement>('[data-search-results] [data-card="chief-pet"]');
  expect(result).not.toBeNull();
  expect(result?.querySelector('[data-row-key="home.chiefBubbleStyle"]')).not.toBeNull();
  const title = result!.querySelector('[data-row-key="home.chiefBubbleStyle"] .row-title')!;
  expect(markedTexts(title).map((one) => one.toLowerCase())).toEqual(["bubble", "style"]);
  // The unset bubble colors read "Bubble Style" (their default label), so they match too, under it.
  const rows = [...result!.querySelectorAll("[data-row-key]")].map((row) => row.getAttribute("data-row-key"));
  expect(rows).toEqual(["home.chiefBubbleStyle", ...BUBBLE_COLORS]);
  expect(page.container.querySelector('[data-search-results] [data-group="settings.group.chiefChat"]')).toBeNull();
  page.unmount();
});

test("search result rows for the pet controls can receive keyboard focus", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  const search = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  await changeValue(search, "Show Chief Pet");
  const enabled = page.container.querySelector<HTMLElement>(
    '[data-search-results] [data-row-key="home.chiefPetEnabled"]',
  )!;
  enabled.focus();
  expect(document.activeElement).toBe(enabled);
  await changeValue(search, "Character");
  const mascot = page.container.querySelector<HTMLElement>(
    '[data-search-results] [data-row-key="home.chiefPetMascot"]',
  )!;
  mascot.focus();
  expect(document.activeElement).toBe(mascot);
  page.unmount();
});

test("the Show Chief Pet search row toggles with Space", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  const search = page.container.querySelector<HTMLInputElement>("[data-settings-search]")!;
  await changeValue(search, "Show Chief Pet");
  const enabled = page.container.querySelector<HTMLElement>(
    '[data-search-results] [data-row-key="home.chiefPetEnabled"]',
  )!;
  enabled.focus();
  await fire(enabled, "keydown", { key: " " });
  expect(page.provider.log.filter((entry) => entry.op === "cmux.settings.set").at(-1)?.params).toMatchObject({
    key: "home.chiefPetEnabled",
    value: true,
  });
  page.unmount();
});
