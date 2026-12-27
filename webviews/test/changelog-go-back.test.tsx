// Going back to an earlier build from the Updated card (GoBack.tsx). A go-back the person cancels at
// the quit dialog leaves cmux running: once the host stops saying it runs, the buttons work again
// (cmux#41013 review: every button stayed disabled on "going").
import { afterAll, beforeAll, expect, test } from "bun:test";
import { settleReact } from "./support/domTeardown";
import { JSDOM } from "jsdom";
import { act } from "react";

const scope = globalThis as Record<string, unknown>;
const keys = ["window", "document", "navigator", "HTMLElement", "IS_REACT_ACT_ENVIRONMENT"] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>");
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };
const goBack = { build: "90", label: "nightly 90 from Nov 10", kept: true, title: "Go Back to nightly 90 from Nov 10" };

test("a go-back that ends without a relaunch frees the buttons", async () => {
  const { createRoot } = await import("react-dom/client");
  const { GoBack } = await import("../src/pages/changelog/GoBack");
  // The host answers once the swap is done and the quit started: nil, the app is going away.
  const actions = { openChangelog: () => undefined, goBack: () => Promise.resolve(null) };
  const root = createRoot(host);
  const draw = (running: boolean) => <GoBack goBack={goBack} running={running} strings={strings} actions={actions} />;
  await act(async () => root.render(draw(false)));
  const entry = () => host.querySelector<HTMLButtonElement>(".wn-goback-entry")!;
  expect(entry().disabled).toBe(false);
  await act(async () => entry().click());
  expect(entry().disabled).toBe(true);
  await act(async () => root.render(draw(true)));
  expect(entry().disabled).toBe(true);
  // The quit was refused: the host's progress ends, and the page hears it.
  await act(async () => root.render(draw(false)));
  expect(entry().disabled).toBe(false);
  await act(async () => root.unmount());
});

test("a card opened while a go-back runs starts busy", async () => {
  const { createRoot } = await import("react-dom/client");
  const { GoBack } = await import("../src/pages/changelog/GoBack");
  const actions = { openChangelog: () => undefined, goBack: () => Promise.resolve(null) };
  const root = createRoot(host);
  await act(async () => root.render(<GoBack goBack={goBack} running strings={strings} actions={actions} />));
  expect(host.querySelector<HTMLButtonElement>(".wn-goback-entry")!.disabled).toBe(true);
  await act(async () => root.render(<GoBack goBack={goBack} running={false} strings={strings} actions={actions} />));
  expect(host.querySelector<HTMLButtonElement>(".wn-goback-entry")!.disabled).toBe(false);
  await act(async () => root.unmount());
});

test("other builds list inherits composer scroller attributes and full-row clickable build rows", async () => {
  const { createRoot } = await import("react-dom/client");
  const { GoBack } = await import("../src/pages/changelog/GoBack");
  const { MINIMAL_SCROLLER_ATTRIBUTE, SHOWN_SCROLLER_ATTRIBUTE } = await import("../src/scrollers");
  const chosen: (string | undefined)[] = [];
  const builds = [
    {
      build: "91",
      version: "1.0.0-nightly.91",
      date: "2026-11-11",
      installed: true,
      kept: false,
      switchable: false,
      pulled: false,
      titles: ["Current build"],
    },
    {
      build: "90",
      version: "1.0.0-nightly.90",
      date: "2026-11-10",
      installed: false,
      kept: true,
      switchable: true,
      pulled: false,
      titles: ["Previous kept build"],
    },
    {
      build: "89",
      version: "1.0.0-nightly.89",
      date: "2026-11-09",
      installed: false,
      kept: false,
      switchable: false,
      pulled: true,
      titles: ["Pulled build"],
    },
    {
      build: "88",
      version: "1.0.0-nightly.88",
      date: "2026-11-08",
      installed: false,
      kept: false,
      switchable: true,
      pulled: false,
      titles: ["Older downloadable build"],
    },
  ];
  const actions = {
    openChangelog: () => undefined,
    goBack: (build?: string) => {
      chosen.push(build);
      return Promise.resolve(null);
    },
    builds: () => Promise.resolve(builds),
  };
  const root = createRoot(host);
  await act(async () =>
    root.render(<GoBack goBack={goBack} builds={builds} open strings={strings} actions={actions} />),
  );
  const list = host.querySelector<HTMLUListElement>(".wn-goback-builds")!;
  expect(list.hasAttribute(SHOWN_SCROLLER_ATTRIBUTE)).toBe(true);
  expect(list.hasAttribute(MINIMAL_SCROLLER_ATTRIBUTE)).toBe(true);

  const items = [...list.querySelectorAll<HTMLLIElement>(".wn-goback-build")];
  expect(items.length).toBe(4);
  // Installed and pulled rows are non-interactive; switchable rows are full-row buttons with no nested button.
  expect(items[0]!.querySelector("button")).toBeNull();
  expect(items[2]!.querySelector("button")).toBeNull();
  const keptRow = items[1]!.querySelector<HTMLButtonElement>("button.wn-goback-build-row")!;
  const olderRow = items[3]!.querySelector<HTMLButtonElement>("button.wn-goback-build-row")!;
  expect(keptRow).not.toBeNull();
  expect(keptRow.querySelector("button")).toBeNull();
  expect(olderRow).not.toBeNull();

  // Clicking non-switchable rows does nothing.
  await act(async () => items[0]!.querySelector<HTMLElement>(".wn-goback-build-row")!.click());
  await act(async () => items[2]!.querySelector<HTMLElement>(".wn-goback-build-row")!.click());
  expect(chosen).toEqual([]);

  // Clicking the change description anywhere inside a switchable row triggers rollback for that build.
  await act(async () => keptRow.querySelector<HTMLElement>(".wn-goback-build-change")!.click());
  expect(chosen).toEqual(["90"]);
  // While busy, all switchable rows disable until the host stops reporting running.
  expect(keptRow.disabled).toBe(true);
  expect(olderRow.disabled).toBe(true);
  await act(async () => root.unmount());
});

test("failed builds load shows failure instead of caching empty, and reopening retries cleanly", async () => {
  const { createRoot } = await import("react-dom/client");
  const { GoBack } = await import("../src/pages/changelog/GoBack");
  let attempts = 0;
  const loadedBuilds = [
    {
      build: "90",
      version: "1.0.0-nightly.90",
      date: "2026-11-10",
      installed: false,
      kept: true,
      switchable: true,
      pulled: false,
      titles: ["Previous kept build"],
    },
  ];
  const actions = {
    openChangelog: () => undefined,
    goBack: () => Promise.resolve(null),
    builds: () => {
      attempts += 1;
      if (attempts === 1) return Promise.reject(new Error("offline"));
      return Promise.resolve(loadedBuilds);
    },
  };
  const root = createRoot(host);
  await act(async () => root.render(<GoBack goBack={goBack} strings={strings} actions={actions} />));

  const toggle = () => host.querySelector<HTMLButtonElement>(".wn-goback-more")!;
  // First open fails: failure item is rendered, not a stuck empty list.
  await act(async () => toggle().click());
  await act(async () => {});
  expect(attempts).toBe(1);
  expect(host.querySelector(".wn-goback-failure")?.textContent).toBe("updates.goBack.failed");

  // Closing and reopening retries actions.builds() and renders the loaded row.
  await act(async () => toggle().click());
  await act(async () => toggle().click());
  await act(async () => {});
  expect(attempts).toBe(2);
  expect(host.querySelectorAll(".wn-goback-build").length).toBe(1);
  expect(host.querySelector(".wn-goback-failure")).toBeNull();
  await act(async () => root.unmount());
});

test("synchronous throw in goBack recovers buttons and GoBackHeaderLink deduplicates in-flight clicks", async () => {
  const { createRoot } = await import("react-dom/client");
  const { GoBack, GoBackHeaderLink } = await import("../src/pages/changelog/GoBack");
  let calls = 0;
  let resolveHeader!: (value: string | null) => void;
  const syncThrowActions = {
    openChangelog: () => undefined,
    goBack: () => {
      throw new Error("sync boom");
    },
  };
  const root = createRoot(host);
  await act(async () => root.render(<GoBack goBack={goBack} strings={strings} actions={syncThrowActions} />));
  const entry = () => host.querySelector<HTMLButtonElement>(".wn-goback-entry")!;
  await act(async () => entry().click());
  await act(async () => {});
  expect(entry().disabled).toBe(false);
  expect(host.querySelector(".wn-goback-failure")?.textContent).toBe("updates.goBack.failed");

  const headerActions = {
    openChangelog: () => undefined,
    goBack: () => {
      calls += 1;
      return new Promise<string | null>((resolve) => {
        resolveHeader = resolve;
      });
    },
  };
  await act(async () => root.render(<GoBackHeaderLink goBack={goBack} strings={strings} actions={headerActions} />));
  const link = () => host.querySelector<HTMLButtonElement>(".wn-goback-headlink")!;
  await act(async () => {
    link().click();
    link().click();
  });
  expect(calls).toBe(1);
  expect(link().disabled).toBe(true);
  await act(async () => {
    resolveHeader(null);
    await Promise.resolve();
  });
  expect(link().disabled).toBe(false);
  await act(async () => root.unmount());
});
