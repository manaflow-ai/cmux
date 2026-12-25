// Settings opens on General, and General's first card is Text Size (David Beyer, Nov 20: "Settings is
// overwhelming", he could not find a sidebar font size). One choice writes appearance.metrics.chromeFontSize,
// which sizes the sidebar, tabs, menus and chat together; the density choice beside it writes appearance.density.
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";
import { CUSTOM_DENSITIES_KEY, CUSTOM_DENSITY_KEY, DENSITY_KEY, TEXT_SIZE_KEY } from "./density";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage } = await import("./testing");
let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const value = (key: string) => page!.store.getSnapshot().rows.get(key)?.value ?? null;
const size = (id: string) => page!.container.querySelector<HTMLInputElement>(`input[data-text-size="${id}"]`)!;
const density = (id: string) => page!.container.querySelector<HTMLInputElement>(`input[data-density-choice="${id}"]`)!;

test("Appearance opens on the Text Size card with all five densities", async () => {
  page = await renderPage({ path: "/settings/appearance", mock: { values: { [DENSITY_KEY]: "cozy" } } });
  const section = page.container.querySelector<HTMLElement>(".section[data-section='appearance']")!;
  const cards = [...section.querySelectorAll<HTMLElement>("[data-card]")].map((card) => card.dataset.card);
  expect(cards[0]).toBe("textSize");
  // Unset is Default, and Default is checked.
  expect(size("default").checked).toBe(true);
  expect(density("cozy").checked).toBe(true);
  expect(density("ultraCompact")).not.toBeNull();
  expect(density("spacious")).not.toBeNull();
});

test("a size writes the chrome text size in points and picking the density default removes it", async () => {
  page = await renderPage({ path: "/settings/appearance", mock: { values: { [DENSITY_KEY]: "cozy" } } });
  // Default density draws 14 pt chrome text: Larger is two points over it, Largest four.
  await click(size("larger"));
  expect(value(TEXT_SIZE_KEY)).toBe(16);
  expect(size("larger").checked).toBe(true);
  await click(size("largest"));
  expect(value(TEXT_SIZE_KEY)).toBe(18);
  await click(size("default"));
  expect(value(TEXT_SIZE_KEY)).toBeNull();
});

test("the density choice writes appearance.density, and sizes follow the new density's text", async () => {
  page = await renderPage({ path: "/settings/appearance", mock: { values: { [DENSITY_KEY]: "cozy" } } });
  await click(density("compact"));
  expect(value(DENSITY_KEY)).toBe("compact");
  expect(size("smaller").getAttribute("aria-label")).toContain("12 pt");
  expect(page.container.querySelector(".ui-size-rail-value")?.textContent).toBe("13 pt");
  expect(value(TEXT_SIZE_KEY)).toBeNull();
  await click(size("large"));
  expect(value(TEXT_SIZE_KEY)).toBe(14);
});

test("a saved size keeps its position as density changes and can return to the inherited size", async () => {
  page = await renderPage({
    path: "/settings/appearance",
    mock: { values: { [DENSITY_KEY]: "compact", [TEXT_SIZE_KEY]: 14 } },
  });
  const [smaller, larger] = page.container.querySelectorAll<HTMLButtonElement>(".ui-size-rail-end");
  const thumb = page.container.querySelector<HTMLElement>(".ui-size-rail-thumb")!;
  const initial = thumb.style.left;
  expect(initial).not.toBe("");
  for (const id of ["ultraCompact", "cozy", "comfortable", "spacious", "compact"]) {
    await click(density(id));
    expect(value(TEXT_SIZE_KEY)).toBe(14);
    expect(thumb.style.left).toBe(initial);
    expect(smaller.disabled).toBe(false);
  }
  await click(smaller);
  expect(value(TEXT_SIZE_KEY)).toBeNull();
  expect(smaller.disabled).toBe(false);
  await click(larger);
  expect(value(TEXT_SIZE_KEY)).toBe(14);
  expect(thumb.style.left).toBe(initial);
  await click(density("cozy"));
  expect(size("default").checked).toBe(true);
  await click(size("default"));
  expect(value(TEXT_SIZE_KEY)).toBeNull();
});

test("a 9 pt custom density can step up to 10 and return to its inherited size", async () => {
  const custom = { id: "tiny", name: "Tiny", fontSize: 9, level: 0 };
  page = await renderPage({
    path: "/settings/appearance",
    mock: { values: { [CUSTOM_DENSITIES_KEY]: [custom], [CUSTOM_DENSITY_KEY]: custom.id } },
  });
  const [smaller, larger] = page.container.querySelectorAll<HTMLButtonElement>(".ui-size-rail-end");
  const thumb = page.container.querySelector<HTMLElement>(".ui-size-rail-thumb")!;
  expect(parseFloat(thumb.style.left)).toBeGreaterThan(0);
  expect(smaller.disabled).toBe(true);
  await click(larger);
  expect(value(TEXT_SIZE_KEY)).toBe(10);
  await click(smaller);
  expect(value(TEXT_SIZE_KEY)).toBeNull();
  expect(page.container.querySelector(".ui-size-rail-value")?.textContent).toBe("9 pt");
});

test("every density can restore its inherited size after selecting another point size", async () => {
  page = await renderPage({ path: "/settings/appearance" });
  for (const [id, base] of Object.entries({ ultraCompact: 11, compact: 13, cozy: 14, comfortable: 15, spacious: 17 })) {
    await click(density(id));
    await click(size("larger"));
    expect(value(TEXT_SIZE_KEY)).toBe(base + 2);
    await click(size("default"));
    expect(value(TEXT_SIZE_KEY)).toBeNull();
    expect(page.container.querySelector(".ui-size-rail-value")?.textContent).toBe(`${base} pt`);
  }
});
