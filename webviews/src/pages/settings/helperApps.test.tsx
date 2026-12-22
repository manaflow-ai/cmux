// Settings > Extensions > Helper Apps: the sample helper cmux carries is listed first, so a fresh
// install has a helper to open, then each added one. Open forwards the helper's id and keeps the row;
// Remove asks first what to do with the data the helper saved, then takes it out of the list; the
// sample has no Remove.
import { act, type ReactNode } from "react";
import { QueryClientProvider } from "@tanstack/react-query";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { MockSettingsProvider } from "./mockProvider";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderCard, settle, click } = await import("./testing");
const { useStore } = await import("./context");
const { HelperAppsCard } = await import("./components/HelperAppsCard");
const { CATEGORY_CARDS } = await import("./categories");

function WithQuery({ children }: { children: ReactNode }) {
  const store = useStore();
  return <QueryClientProvider client={store.queryClient}>{children}</QueryClientProvider>;
}

const CLOCK = "7WLXT3NR37.dev.example.clock";

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const card = () => page!.container.querySelector<HTMLElement>('[data-card="helperApps"]')!;
const rowIDs = () => [...card().querySelectorAll<HTMLElement>("[data-helper-app]")].map((row) => row.dataset.helperApp);
const button = (id: string, action: string) =>
  card().querySelector<HTMLButtonElement>(`[data-helper-app="${id}"] [data-helper-app-action="${action}"]`);

async function open(setup?: (provider: MockSettingsProvider) => void) {
  page = await renderCard(
    <WithQuery>
      <HelperAppsCard />
    </WithQuery>,
    { setup },
  );
  await settle();
  return page;
}

test("Helper Apps is a Settings card", () => {
  expect(CATEGORY_CARDS).toContain("helperApps");
});

test("the sample helper comes first, marked as part of cmux, then the added ones with their path", async () => {
  await open();
  expect(rowIDs()).toEqual(["cmux.sample", "7WLXT3NR37.dev.example.clock", "folder:Notes.app"]);
  const sample = card().querySelector<HTMLElement>('[data-helper-app="cmux.sample"]')!;
  expect(sample.textContent).toContain("Sample Helper");
  expect(sample.querySelector("[data-helper-app-detail]")!.textContent).toBe("Comes with cmux");
  const clock = card().querySelector<HTMLElement>('[data-helper-app="7WLXT3NR37.dev.example.clock"]')!;
  expect(clock.querySelector("[data-helper-app-detail]")!.textContent).toBe("/Applications/Clock.app");
});

test("Open forwards the helper's id and keeps the row", async () => {
  await open();
  await click(button("cmux.sample", "open")!);
  await settle();
  expect(page!.provider.helperAppRuns).toEqual([{ action: "open", id: "cmux.sample" }]);
  expect(rowIDs()).toContain("cmux.sample");
});

test("Remove asks what to do with the app's data; Cancel keeps the app; the sample has no Remove", async () => {
  await open();
  expect(button("cmux.sample", "remove")).toBeNull();
  await click(button(CLOCK, "remove")!);
  await settle();
  expect(card().querySelector("[data-helper-app-confirm]")!.textContent).toContain("Remove Clock?");
  expect(page!.provider.helperAppRuns).toEqual([]);
  await click(button(CLOCK, "cancel")!);
  await settle();
  expect(card().querySelector("[data-helper-app-confirm]")).toBeNull();
  expect(rowIDs()).toEqual(["cmux.sample", CLOCK, "folder:Notes.app"]);
});

/** A key pressed where the keyboard is; whether the page let the button have it. */
async function press(key: string, repeat = false): Promise<boolean> {
  let reached = true;
  await act(async () => {
    reached = document.activeElement!.dispatchEvent(
      new window.KeyboardEvent("keydown", { key, repeat, bubbles: true, cancelable: true }),
    );
  });
  await settle();
  return reached;
}

test("Remove's question starts on the choice that keeps the data; Escape cancels it and removes nothing", async () => {
  await open();
  await click(button(CLOCK, "remove")!);
  await settle();
  expect(document.activeElement).toBe(button(CLOCK, "removeKeep"));
  await press("Escape");
  expect(card().querySelector("[data-helper-app-confirm]")).toBeNull();
  expect(document.activeElement).toBe(button(CLOCK, "remove"));
  expect(page!.provider.helperAppRuns).toEqual([]);
  expect(rowIDs()).toEqual(["cmux.sample", CLOCK, "folder:Notes.app"]);
});

// A button's own Return is the browser's: the page must stop only the one still held from Remove.
test("a Return held on Remove answers nothing, a new one answers the button it is on, never the delete", async () => {
  await open();
  await click(button(CLOCK, "remove")!);
  await settle();
  expect(await press("Enter", true)).toBe(false);
  expect(await press("Enter")).toBe(true);
  expect(document.activeElement).toBe(button(CLOCK, "removeKeep"));
  expect(button(CLOCK, "removeDelete")!.type).toBe("button");
  expect(card().querySelector("form")).toBeNull();
  expect(page!.provider.helperAppRuns).toEqual([]);
});

// A helper put in the helpers folder is listed with its path; Open forwards its id (the app asks on its card
// before it runs); it has no Remove, since nothing was added.
test("a helper in the helpers folder opens by its id and has no Remove", async () => {
  await open();
  const row = card().querySelector<HTMLElement>('[data-helper-app="folder:Notes.app"]')!;
  expect(row.querySelector("[data-helper-app-detail]")!.textContent).toContain("cmux-next/helpers/Notes.app");
  expect(button("folder:Notes.app", "remove")).toBeNull();
  await click(button("folder:Notes.app", "open")!);
  await settle();
  expect(page!.provider.helperAppRuns).toEqual([{ action: "open", id: "folder:Notes.app" }]);
});

test("Show Helpers Folder asks the app to show the folder", async () => {
  await open();
  const show = card().querySelector<HTMLButtonElement>('[data-helper-apps-action="folder"]')!;
  expect(show.textContent).toBe("Show Helpers Folder");
  await click(show);
  await settle();
  expect(page!.provider.helperAppRuns).toEqual([{ action: "folder" }]);
});

for (const [choice, data] of [
  ["removeKeep", "keep"],
  ["removeDelete", "delete"],
] as const) {
  test(`${choice} takes the helper out and says to ${data} its data`, async () => {
    await open();
    await click(button(CLOCK, "remove")!);
    await settle();
    await click(button(CLOCK, choice)!);
    await settle();
    expect(page!.provider.helperAppRuns).toEqual([{ action: "remove", id: CLOCK, data }]);
    expect(rowIDs()).toEqual(["cmux.sample", "folder:Notes.app"]);
  });
}

test("no helper: one line; cmux not up: one line", async () => {
  await open((provider) => {
    provider.helperApps = { available: true, helpers: [] };
  });
  expect(card().querySelector("[data-helper-apps-empty]")!.textContent).toBe("You have no helper apps.");
  page!.unmount();
  await open((provider) => {
    provider.helperApps = { available: false };
  });
  expect(card().querySelector("[data-helper-apps-unavailable]")).not.toBeNull();
  expect(rowIDs()).toEqual([]);
});

const badge = (id: string) => card().querySelector<HTMLElement>(`[data-helper-app="${id}"] [data-helper-app-badge]`);

test("a helper's badge shows beside its name, its count as the tab pill reads it; 0 shows none", async () => {
  await open((provider) => {
    provider.helperApps = {
      available: true,
      helpers: (provider.helperApps.helpers ?? []).map((row) => ({ ...row, badge: row.bundled ? 3 : 0 })),
    };
  });
  expect(badge("cmux.sample")!.textContent).toBe("3");
  expect(badge("cmux.sample")!.getAttribute("aria-label")).toBe("Badge: 3");
  expect(badge("7WLXT3NR37.dev.example.clock")).toBeNull();
  const { badgeLabel } = await import("./components/helperBadgeLabel");
  expect(badgeLabel(99)).toBe("99");
  expect(badgeLabel(120)).toBe("99+");
});

test("a badge the app pushes shows without a reload, and clearing it takes it off", async () => {
  await open();
  expect(badge("cmux.sample")).toBeNull();
  const samplePath = page!.provider.helperApps.helpers![0]!.path;
  await act(async () => page!.provider.setHelperBadges({ [samplePath]: 5 }));
  await settle();
  expect(badge("cmux.sample")!.textContent).toBe("5");
  await act(async () => page!.provider.setHelperBadges({}));
  await settle();
  expect(badge("cmux.sample")).toBeNull();
});
