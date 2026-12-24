// Appearance > BackgroundShelf: compact 3x2 featured shelf with a 0px-split-lock fused popover,
// Gallery / Live tabs, Museum Art collection normalization, Upload / Link / Folder tabs, and Esc dismiss.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { click, renderPage, settle } = await import("./testing");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const SAMPLE_BACKDROPS = [
  { id: "desktop", title: "Desktop Wallpaper", attribution: "", collection: "apple", collection_title: "Apple" },
  {
    id: "dahl-dresden-moonlight",
    title: "View of Dresden by Moonlight",
    attribution: "Johan Christian Dahl",
    collection: "darkArt",
    collection_title: "Dark Art",
  },
  {
    id: "van-gogh-starry-night",
    title: "The Starry Night",
    attribution: "Vincent van Gogh",
    collection: "museumIcons",
    collection_title: "Museum Icons",
  },
  {
    id: "monet-waterlily-pond",
    title: "The Water-Lily Pond",
    attribution: "Claude Monet",
    collection: "calm",
    collection_title: "Calm",
  },
  {
    id: "sonoma-live",
    title: "Sonoma Graphic",
    attribution: "macOS",
    collection: "video",
    collection_title: "Moving wallpapers",
    video: true,
    downloaded: true,
  },
];

async function renderAppearance() {
  page = await renderPage({
    path: "/settings/appearance",
    mock: {
      values: { "appearance.background": "none" },
    },
  });
  await act(async () =>
    page!.provider.setHost({
      ...page!.provider.host,
      backdrops: SAMPLE_BACKDROPS,
    }),
  );
  await settle();
  return page;
}

test("closed shelf shows 6 single-row tiles, Show more (N), and Upload | Link | Folder segmented control", async () => {
  const rendered = await renderAppearance();
  const shelf = rendered.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  expect(shelf).not.toBeNull();
  const tiles = [...shelf.querySelectorAll(".bg-shelf-grid .bg-shelf-tile")];
  expect(tiles.length).toBe(6);
  expect(tiles[0]?.querySelector(".bg-shelf-name")?.textContent?.trim()).toBe("None");
  expect(tiles[1]?.querySelector(".bg-shelf-name")?.textContent?.trim()).toBe("Desktop");
  expect(tiles[5]?.querySelector(".bg-shelf-name")?.textContent?.trim()).toBe("Shuffle");

  const toggle = shelf.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]")!;
  expect(toggle.textContent?.trim()).toBe("Show more (4)");
  expect(toggle.getAttribute("aria-expanded")).toBe("false");

  const closedSeg = shelf.querySelector<HTMLElement>('[data-bg-custom-seg="closed"]')!;
  const segLabels = [...closedSeg.querySelectorAll("button")].map((b) => b.textContent?.trim());
  expect(segLabels).toEqual(["Upload", "Link", "Folder"]);
  expect(document.querySelector("[data-bg-shelf-drawer]")).toBeNull();
});

test("Show more opens fused popover with Gallery / Live tabs, Museum Art label, and silent Esc dismiss", async () => {
  const rendered = await renderAppearance();
  const shelf = rendered.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  await click(shelf.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]")!);

  const popover = document.querySelector<HTMLElement>("[data-bg-shelf-drawer]")!;
  expect(popover).not.toBeNull();
  expect(popover.querySelector("[data-bg-shelf-close]")?.textContent?.trim()).toBe("Show less");
  expect(popover.querySelector('[data-bg-pop-tab="gallery"]')?.textContent?.trim()).toBe("Gallery (3)");
  expect(popover.querySelector('[data-bg-pop-tab="live"]')?.textContent?.trim()).toBe("Live (1)");

  const openSeg = popover.querySelector<HTMLElement>('[data-bg-custom-seg="open"]')!;
  expect([...openSeg.querySelectorAll("button")].map((b) => b.textContent?.trim())).toEqual([
    "Upload",
    "Link",
    "Folder",
  ]);

  // Status bar shows Active label without Esc hint, item count, or Remove button.
  const status = popover.querySelector<HTMLElement>(".bg-pop-status")!;
  expect(status.textContent).toContain("Active:");
  expect(status.textContent).toContain("None");
  expect(status.textContent).not.toContain("Esc");
  expect(status.textContent).not.toContain("shown");
  expect(popover.textContent).not.toContain("Remove");

  // Collection Select renames Museum Icons -> Museum Art.
  const colTrigger = popover.querySelector<HTMLButtonElement>(".bg-pop-col-trigger")!;
  await click(colTrigger);
  const optionTexts = [...document.querySelectorAll<HTMLElement>(".ui-select-option")].map((el) =>
    el.textContent?.trim(),
  );
  expect(optionTexts).toContain("Museum Art");
  expect(optionTexts).not.toContain("Museum Icons");

  // Escape closes the nested Select first without closing the Background popover.
  await act(async () => {
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(document.querySelector("[data-bg-shelf-drawer]")).not.toBeNull();

  // Picking a tile writes appearance.background and updates Active status.
  const starryTile = [...popover.querySelectorAll<HTMLButtonElement>(".bg-pop-tile")].find((b) =>
    b.textContent?.includes("The Starry Night"),
  )!;
  await click(starryTile);
  expect(rendered.store.getSnapshot().rows.get("appearance.background")?.value).toBe("van-gogh-starry-night");
  expect(popover.querySelector(".bg-pop-status")?.textContent).toContain("The Starry Night");

  // Switching to Live tab lists live wallpapers.
  await click(popover.querySelector<HTMLButtonElement>('[data-bg-pop-tab="live"]')!);
  const liveTiles = [...popover.querySelectorAll<HTMLButtonElement>(".bg-pop-tile")].map((b) => b.textContent?.trim());
  expect(liveTiles).toEqual(["LiveSonoma Graphic"]);

  // Escape now closes the Background popover.
  await act(async () => {
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  await settle();
  expect(document.querySelector("[data-bg-shelf-drawer]")).toBeNull();
});

test("clicking Upload, Link, or Folder from closed footer opens popover directly on that custom tab", async () => {
  const rendered = await renderAppearance();
  const shelf = rendered.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;

  await click(shelf.querySelector<HTMLButtonElement>('[data-bg-custom-seg="closed"] [data-bg-source-tab="link"]')!);
  const popover = document.querySelector<HTMLElement>("[data-bg-shelf-drawer]")!;
  expect(popover.querySelector('[data-bg-pane="link"]')).not.toBeNull();
  expect(popover.querySelector('[data-card="backdrop-link"]')).not.toBeNull();

  await click(popover.querySelector<HTMLButtonElement>('[data-bg-custom-seg="open"] [data-bg-source-tab="upload"]')!);
  expect(popover.querySelector('[data-bg-pane="upload"]')).not.toBeNull();

  await click(popover.querySelector<HTMLButtonElement>('[data-bg-custom-seg="open"] [data-bg-source-tab="folder"]')!);
  expect(popover.querySelector('[data-bg-pane="folder"]')).not.toBeNull();

  await click(popover.querySelector<HTMLButtonElement>("[data-bg-shelf-close]")!);
  expect(document.querySelector("[data-bg-shelf-drawer]")).toBeNull();
});

test("upward popover shows 6 quick-pick ovals on top right and keeps bottom anchor locked across Live tab", async () => {
  const rendered = await renderAppearance();
  const shelf = rendered.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  const toggle = shelf.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]")!;
  const scroller = shelf.closest(".content") as HTMLElement | null;

  // Simulate tight space below the footer so Auto resolves to upward direction.
  toggle.getBoundingClientRect = () =>
    ({ top: 760, bottom: 787, left: 260, right: 404, width: 144, height: 27, x: 260, y: 760, toJSON() {} }) as DOMRect;
  if (scroller) {
    scroller.getBoundingClientRect = () =>
      ({ top: 0, bottom: 860, left: 200, right: 1000, width: 800, height: 860, x: 200, y: 0, toJSON() {} }) as DOMRect;
  }

  await click(toggle);
  const popover = document.querySelector<HTMLElement>("[data-bg-shelf-drawer]")!;
  expect(popover.dataset.direction).toBe("up");
  expect(popover.style.bottom).not.toBe("");
  expect(popover.style.top).toBe("");

  const swatches = popover.querySelectorAll<HTMLButtonElement>("[data-bg-quick-swatches] .bg-pop-swatch");
  expect(swatches.length).toBe(6);

  // Switching to Live keeps the bottom anchor and scroll container height unchanged.
  const bottomBefore = popover.style.bottom;
  const scrollHeightBefore = popover.querySelector<HTMLElement>(".bg-pop-scroll")!.style.height;
  await click(popover.querySelector<HTMLButtonElement>('[data-bg-pop-tab="live"]')!);
  expect(popover.style.bottom).toBe(bottomBefore);
  expect(popover.querySelector<HTMLElement>(".bg-pop-scroll")!.style.height).toBe(scrollHeightBefore);

  // Clicking a quick-pick oval applies that background.
  await click(swatches[5]!);
  expect(rendered.store.getSnapshot().rows.get("appearance.background")?.value).toBe("daily");
});

// https://github.com/manaflow-ai/cmux/issues/83982: None used to write Background visibility 1, so 80% became 100%.
test("choosing None keeps the Background visibility the person set", async () => {
  page = await renderPage({
    path: "/settings/appearance",
    mock: { values: { "appearance.background": "van-gogh-starry-night", "appearance.backgroundOpacity": 0.8 } },
  });
  await act(async () => page!.provider.setHost({ ...page!.provider.host, backdrops: SAMPLE_BACKDROPS }));
  await settle();
  const shelf = page.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  const none = [...shelf.querySelectorAll<HTMLButtonElement>(".bg-shelf-grid .bg-shelf-tile")].find(
    (b) => b.querySelector(".bg-shelf-name")?.textContent?.trim() === "None",
  )!;
  await click(none);
  const rows = page.store.getSnapshot().rows;
  expect(rows.get("appearance.background")?.value).toBe("none");
  expect(rows.get("appearance.backgroundOpacity")?.value).toBe(0.8);
});
