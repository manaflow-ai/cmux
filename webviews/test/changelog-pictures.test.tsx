// The notes can carry pictures and clips (release-notes.py), but the changelog shows none (Lucas
// 2026-12-08): not a digest entry's highlight picture, not a clip, not a before/after pair. The
// shared Media part keeps its own test (offscreen clips) for the surfaces that still use it.
import { afterAll, beforeAll, expect, mock, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { ReleaseNotes } from "../src/pages/changelog/types";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { releaseView } = await importWithDom(() => import("../src/pages/changelog/model"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "Node",
  "Element",
  "getComputedStyle",
  "location",
  "IS_REACT_ACT_ENVIRONMENT",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;

beforeAll(() => {
  // pretendToBeVisual: the lightbox is a Base UI dialog, whose open transition waits a frame.
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    url: "cmux-page://cmux.changelog/#/?design=ledger",
    pretendToBeVisual: true,
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    location: dom.window.location,
    IS_REACT_ACT_ENVIRONMENT: true,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

const picture = "data:image/gif;base64,R0lGODlhAQABAAAAACw=";
const video = "data:video/mp4;base64,AAAA";

function nightly(): ReleaseNotes {
  return {
    build: "3937488754203",
    shortVersion: "1.0.0-nightly.3937488754203",
    date: "2026-10-21",
    changes: [],
    // As release-notes.py writes a highlight: its file name as the id, its PR's picture as media.
    highlights: [
      {
        id: "Group_Band_Colors",
        title: "Group labels keep their band color",
        body: "A label keeps its band's color.",
        category: "improved",
        media: [{ url: picture, sha256: "0".repeat(64), kind: "image", alt: "Groups with colored labels" }],
      },
    ],
    // As digest.py writes the same file: a normalized id and no picture.
    whatsNew: {
      version: "1.0.0-nightly.3937488754203",
      channel: "nightly",
      date: "2026-10-21",
      headline: { en: "Group labels keep their band color" },
      entries: [
        {
          id: "group-band-colors",
          category: "improved",
          title: { en: "Group labels keep their band color" },
          summary: { en: "A label keeps its band's color." },
        },
      ],
    },
  };
}

test("a digest entry does not take its highlight file's picture", () => {
  const view = releaseView(nightly(), "en");
  const items = [view.hero, ...view.groups.flatMap((g) => g.items)].filter((i) => i !== undefined);
  expect(items).toHaveLength(1);
  expect(items[0]!.media).toBeUndefined();
  expect(view.hero).toBeUndefined();
});

test("in another language the highlight file and its digest entry stay one change", () => {
  const notes = nightly();
  notes.whatsNew!.entries[0]!.title.ja = "グループのラベルは帯の色を保つ";
  notes.whatsNew!.entries[0]!.summary.ja = "ラベルは帯の色のままです。";
  const view = releaseView(notes, "ja");
  const items = [view.hero, ...view.groups.flatMap((g) => g.items)].filter((i) => i !== undefined);
  expect(items.map((i) => i.title)).toEqual(["グループのラベルは帯の色を保つ"]);
  expect(items[0]!.media).toBeUndefined();
});

test("the page shows no picture or clip from the notes", async () => {
  const { MockChangelogProvider } = await import("../src/pages/changelog/mockProvider");
  const { mountChangelogPage } = await import("../src/pages/changelog/main");
  const withClip = nightly();
  withClip.highlights.push({
    id: "tour",
    title: "A new tour",
    body: "Watch it.",
    category: "new",
    media: [{ url: video, sha256: "0".repeat(64), kind: "video", alt: "The tour" }],
  });
  const root = dom.window.document.createElement("div");
  dom.window.document.body.append(root);
  await act(async () => {
    mountChangelogPage(root, new MockChangelogProvider([withClip] as never) as never);
  });
  // Until the notes load and the changes render: a condition, not a fixed delay.
  for (let turn = 0; turn < 50 && !root.textContent?.includes("A new tour"); turn++)
    await act(() => new Promise((resolve) => setTimeout(resolve, 0)));
  expect(root.textContent).toContain("Group labels keep their band color");
  expect(root.textContent).toContain("A new tour");
  expect(root.querySelectorAll("img, video, .cl-media-open").length).toBe(0);
  root.remove();
});

test("offscreen clips have no source until intersection, and observers disconnect", async () => {
  const { createRoot } = await import("react-dom/client");
  const { Media } = await import("../src/pages/changelog/ReleaseParts");
  const observers: Observer[] = [];
  class Observer {
    observe = mock((_element: Element) => undefined);
    unobserve = mock((_element: Element) => undefined);
    disconnect = mock(() => undefined);
    constructor(
      readonly callback: IntersectionObserverCallback,
      readonly options: IntersectionObserverInit,
    ) {
      observers.push(this);
    }
    intersect(target: Element, isIntersecting: boolean) {
      this.callback([{ target, isIntersecting } as IntersectionObserverEntry], this as unknown as IntersectionObserver);
    }
  }
  const previous = scope.IntersectionObserver;
  scope.IntersectionObserver = Observer;
  const container = dom.window.document.createElement("div");
  dom.window.document.body.append(container);
  const root = createRoot(container);
  const media = { light: video, dark: video, alt: "The colored labels", video: true };
  try {
    await act(async () =>
      root.render(
        <>
          <Media media={media} />
          <Media media={media} />
        </>,
      ),
    );
    const players = container.querySelectorAll("video");
    expect(players).toHaveLength(2);
    expect(observers).toHaveLength(1);
    expect(observers[0]!.observe).toHaveBeenCalledWith(players[0]);
    expect(observers[0]!.observe).toHaveBeenCalledWith(players[1]);
    expect(observers[0]!.options.rootMargin).toBe("200px 0px");
    for (const player of players) {
      expect(player.hasAttribute("src")).toBe(false);
      expect(player.autoplay).toBe(false);
    }
    await act(async () => observers[0]!.intersect(players[0]!, false));
    expect(players[0]!.hasAttribute("src")).toBe(false);
    expect(observers[0]!.unobserve).not.toHaveBeenCalled();
    expect(observers[0]!.disconnect).not.toHaveBeenCalled();
    await act(async () => observers[0]!.intersect(players[0]!, true));
    expect(players[0]!.getAttribute("src")).toBe(video);
    expect(players[0]!.autoplay).toBe(true);
    expect(observers[0]!.unobserve).toHaveBeenCalledWith(players[0]);
    expect(observers[0]!.disconnect).not.toHaveBeenCalled();
    expect(players[1]!.hasAttribute("src")).toBe(false);
    expect(players[1]!.autoplay).toBe(false);
  } finally {
    await act(async () => root.unmount());
    container.remove();
    if (previous === undefined) delete scope.IntersectionObserver;
    else scope.IntersectionObserver = previous;
  }
  // Includes the second clip, which never approached the viewport.
  for (const observer of observers) expect(observer.disconnect).toHaveBeenCalled();
});
