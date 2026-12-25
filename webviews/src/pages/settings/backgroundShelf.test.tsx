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

test("BackgroundShelf popover rAF-coalesces scroll/resize tracking and skips redundant pop.style.width writes", async () => {
  const rendered = await renderAppearance();
  const shelf = rendered.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  const toggle = shelf.querySelector<HTMLButtonElement>("[data-bg-shelf-toggle]")!;
  const card = (shelf.closest(".rows") as HTMLElement | null) ?? shelf;
  const scroller = shelf.closest(".content") as HTMLElement | null;
  expect(scroller).toBeTruthy();

  let cardRectCalls = 0;
  card.getBoundingClientRect = () => {
    cardRectCalls += 1;
    return {
      top: 200,
      bottom: 380,
      left: 240,
      right: 760,
      width: 520,
      height: 180,
      x: 240,
      y: 200,
      toJSON() {},
    } as DOMRect;
  };
  toggle.getBoundingClientRect = () =>
    ({ top: 340, bottom: 367, left: 260, right: 404, width: 144, height: 27, x: 260, y: 340, toJSON() {} }) as DOMRect;
  scroller!.getBoundingClientRect = () =>
    ({ top: 0, bottom: 860, left: 200, right: 1000, width: 800, height: 860, x: 200, y: 0, toJSON() {} }) as DOMRect;

  await click(toggle);
  const popover = document.querySelector<HTMLElement>("[data-bg-shelf-drawer]")!;
  expect(popover.style.width).toBe("520px");

  let widthWrites = 0;
  let currentWidth = popover.style.width;
  Object.defineProperty(popover.style, "width", {
    configurable: true,
    get: () => currentWidth,
    set: (value: string) => {
      widthWrites += 1;
      currentWidth = value;
    },
  });

  const origRaf = window.requestAnimationFrame;
  const origCaf = window.cancelAnimationFrame;
  let nextId = 1;
  const queued = new Map<number, FrameRequestCallback>();
  window.requestAnimationFrame = (cb: FrameRequestCallback) => {
    const id = nextId++;
    queued.set(id, cb);
    return id;
  };
  window.cancelAnimationFrame = (id: number) => {
    queued.delete(id);
  };

  try {
    const baselineCardRects = cardRectCalls;
    // 12 scroll + resize events within one frame coalesce into 1 rAF tracking pass.
    for (let i = 0; i < 6; i++) {
      scroller!.dispatchEvent(new window.Event("scroll"));
      window.dispatchEvent(new window.Event("resize"));
    }
    expect(cardRectCalls).toBe(baselineCardRects);
    expect(queued.size).toBe(1);

    act(() => {
      const batch = [...queued.values()];
      queued.clear();
      for (const cb of batch) cb(16);
    });
    expect(cardRectCalls).toBe(baselineCardRects + 1);
    // Unchanged card width skips pop.style.width write so offsetTop/offsetHeight do not force layout.
    expect(widthWrites).toBe(0);
  } finally {
    window.requestAnimationFrame = origRaf;
    window.cancelAnimationFrame = origCaf;
  }
});
