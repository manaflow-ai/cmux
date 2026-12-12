// Settings > Chief > Chat: the Chief Chat card draws the chat's Bubble Style (`home.chiefBubbleStyle`)
// and Show the Feed in Chief (`home.feedInChief`) as plain rows. The bubble colors every chat starts
// with (`home.bubbleColors.*`) show in the same card, after them.
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { changeValue, renderPage, settle } = await import("./testing");

const CHIEF_PAGE = "/settings/chief";
const CHAT_GROUP = '[data-group="settings.group.chiefChat"]';
const BUBBLE_COLORS = ["sent", "sentText", "received", "receivedText"].map((role) => `home.bubbleColors.${role}`);

test("Chief Chat draws Bubble Style, then Show the Feed in Chief, once each", async () => {
  const page = await renderPage({ path: CHIEF_PAGE });
  await settle();
  const group = page.container.querySelector<HTMLElement>(`.content ${CHAT_GROUP}`)!;
  expect(group).not.toBeNull();
  const rows = [...group.querySelectorAll("[data-row-key]")].map((row) => row.getAttribute("data-row-key"));
  expect(rows.filter((key) => key === "home.chiefBubbleStyle" || key === "home.feedInChief")).toEqual([
    "home.chiefBubbleStyle",
    "home.feedInChief",
  ]);
  expect(page.container.querySelectorAll('[data-row-key="home.chiefBubbleStyle"]')).toHaveLength(1);
  expect(page.container.querySelectorAll('[data-row-key="home.feedInChief"]')).toHaveLength(1);
  page.unmount();
});

test("Chief Chat draws the four bubble colors in the card, with no More Options", async () => {
  const page = await renderPage({ path: CHIEF_PAGE });
  await settle();
  const group = page.container.querySelector<HTMLElement>(`.content ${CHAT_GROUP}`)!;
  expect(group.querySelector(".more-options")).toBeNull();
  for (const key of BUBBLE_COLORS) {
    const row = group.querySelector(`[data-row-key="${key}"]`);
    expect(row).not.toBeNull();
    const hex = row?.querySelector<HTMLInputElement>("input.hex")?.getAttribute("placeholder") ?? "";
    expect(hex).toMatch(/^#[0-9A-F]{6}$/);
    expect(row?.querySelector<HTMLInputElement>('input[type="color"]')?.value).toBe(hex.toLowerCase());
  }
  page.unmount();
});

test("search finds Show the Feed in Chief in the Chief Chat group", async () => {
  const page = await renderPage({ path: CHIEF_PAGE });
  await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, "Show the Feed");
  await settle();
  const result = page.container.querySelector<HTMLElement>(`[data-search-results] ${CHAT_GROUP}`);
  expect(result?.querySelector('[data-row-key="home.feedInChief"]')).not.toBeNull();
  page.unmount();
});

// A search result opens a row's home: Bubble Style's is Chief's Chat card.
test("a search result for Bubble Style lands on its row in Chief Chat", async () => {
  const page = await renderPage({ path: `${CHIEF_PAGE}?focus=home.chiefBubbleStyle` });
  await settle();
  const row = page.container.querySelector<HTMLElement>(`${CHAT_GROUP} [data-row-key="home.chiefBubbleStyle"]`)!;
  expect(row.contains(document.activeElement)).toBe(true);
  page.unmount();
});

test("search lists Bubble Style under Chief", async () => {
  const page = await renderPage({ path: CHIEF_PAGE });
  await changeValue(page.container.querySelector<HTMLInputElement>("[data-settings-search]")!, "Bubble Style");
  await settle();
  const group = page.container.querySelector<HTMLElement>('[data-search-results] [data-search-section="chief"]');
  expect(group).not.toBeNull();
  const rows = [...group!.querySelectorAll("[data-row-key]")].map((row) => row.getAttribute("data-row-key"));
  expect(rows).toContain("home.chiefBubbleStyle");
  page.unmount();
});
