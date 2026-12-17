// l10n-allow-file: test fixtures.
// Lawrence 2026-11-07, on the sidebar's Updated card, whose change list grew up out of the bottom card
// over the sidebar's rows: "i dont like how it expands upwards, also it looks very bad who keeps on
// making this bad ? show me variations that it looks better".
//
// The shipped card stays still: resting on it opens no list in the card and asks the host for no
// room above it (the native host opens the changes beside the sidebar instead, in the hover card
// window). That popover's page reads whole: what the app updated to, the full version, What's New,
// and every change's title, never cut.
import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { UpdateHighlights } from "../src/pages/changelog/updateHighlights";
import { teardownDom } from "./support/domTeardown";

const longTitle =
  "Chats you have not read yet and chats an agent is running now show in two sections at the top of the sidebar";
const data: UpdateHighlights = {
  version: "1.0.0-nightly.4241815985601",
  build: "4241815985601",
  fromVersion: "1.0.0-nightly.4230000000001",
  fromBuild: "4230000000001",
  source: "whatsNew",
  language: "en",
  items: [
    {
      id: "computer-use",
      title: "Computer Use in agent chats",
      summary: "Agents can drive apps on your Mac.",
      category: "new",
    },
    { id: "unread", title: longTitle, summary: null, category: "new" },
  ],
  rest: [{ id: "tabs", title: "Tabs keep their scroll position", summary: null, category: "fixed" }],
  moreCount: 1,
  changelog: { from: "1.0.0-nightly.4230000000001", to: "1.0.0-nightly.4241815985601" },
};

describe("the Updated card's changes", () => {
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Element",
    "Node",
    "IS_REACT_ACT_ENVIRONMENT",
    "ResizeObserver",
    "requestAnimationFrame",
  ] as const;
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  let dom: JSDOM;
  let root: Root | undefined;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><div id=root></div>", { url: "https://cmux.test/#/surface/updated" });
    const { window } = dom;
    Object.defineProperty(window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("wn-preview-body") ? 120 : 0;
      },
    });
    Object.assign(scope, {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Element: window.Element,
      Node: window.Node,
      IS_REACT_ACT_ENVIRONMENT: true,
      ResizeObserver: class {
        observe() {}
        disconnect() {}
        unobserve() {}
      },
      requestAnimationFrame: () => 0,
    });
  });

  afterAll(async () => {
    act(() => root?.unmount());
    await teardownDom(saved, { window: dom.window, scope });
  });

  async function mount(node: React.ReactNode) {
    const { createRoot } = await import("react-dom/client");
    act(() => root?.unmount());
    const host = dom.window.document.getElementById("root")!;
    root = createRoot(host);
    await act(async () => root!.render(node));
    return host;
  }

  test("the shipped card stays still: resting on it opens no list in it and asks for no room above it", async () => {
    const { UpdatedCard } = await import("../src/pages/changelog/UpdateSurfaces");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;
    const sizes: number[] = [];
    // Held open, as a full rest on the card would hold it: the shipped look still opens nothing.
    const host = await mount(
      <UpdatedCard
        data={data}
        strings={createStrings(table)}
        actions={{ openChangelog: () => undefined, dismiss: () => undefined }}
        closeButton={false}
        decoration={null}
        hostPointer={true}
        previewOpen={true}
        onPreviewSize={(height: number) => sizes.push(height)}
      />,
    );
    expect(host.querySelector(".wn-card")?.getAttribute("data-preview")).toBe("closed");
    expect(host.querySelector(".wn-preview")).toBeNull();
    expect(sizes.filter((height) => height > 0)).toEqual([]);
  });

  test("the popover shows the short build and copies the full version", async () => {
    const { UpdatedNotes } = await import("../src/pages/changelog/UpdatedNotes");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;
    const opened: string[] = [];
    const host = await mount(
      <UpdatedNotes
        data={data}
        strings={createStrings(table)}
        actions={{ openChangelog: () => opened.push("open") }}
        mode="beside"
      />,
    );
    expect(host.querySelector(".wn-notes-title")?.textContent).toBe("Updated to Nightly");
    const version = host.querySelector(".wn-notes-version button");
    expect(version?.textContent).toBe("nightly 4241815");
    expect(version?.getAttribute("aria-label")).toContain(data.version);
    const titles = [...host.querySelectorAll(".wn-notes-row-title")].map((title) => title.textContent);
    expect(titles).toEqual(["Computer Use in agent chats", longTitle, "Tabs keep their scroll position"]);
    expect(host.querySelector(".wn-notes-row-detail")?.textContent).toBe("Agents can drive apps on your Mac.");
    const whatsNew = host.querySelector<HTMLButtonElement>(".wn-notes-whatsnew")!;
    expect(whatsNew.textContent).toBe("What's New");
    await act(async () => whatsNew.click());
    await act(async () => host.querySelector<HTMLButtonElement>(".wn-notes-row")!.click());
    expect(opened).toEqual(["open", "open"]);
  });

  test("the titles-only look lists each change's title alone", async () => {
    const { UpdatedNotes } = await import("../src/pages/changelog/UpdatedNotes");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;
    const host = await mount(
      <UpdatedNotes
        data={data}
        strings={createStrings(table)}
        actions={{ openChangelog: () => undefined }}
        mode="beside-titles"
      />,
    );
    expect(host.querySelectorAll(".wn-notes-row-title")).toHaveLength(3);
    expect(host.querySelector(".wn-notes-row-detail")).toBeNull();
  });

  test("RC versions shorten their title and copyable build while keeping the full version on copy", async () => {
    const { UpdatedCard, cardName, cardVersion } = await import("../src/pages/changelog/UpdateSurfaces");
    const { UpdatedNotes } = await import("../src/pages/changelog/UpdatedNotes");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;
    const strings = createStrings(table);
    expect(cardName("2.0.0-rc.4981855505301", strings)).toBe("2.0.0 RC");
    expect(cardVersion("2.0.0-rc.4981855505301")).toBe("2.0.0 rc 4981855");
    expect(cardName("2.0.0", strings)).toBe("2.0.0");
    expect(cardVersion("2.0.0")).toBe("2.0.0");

    const rcData: UpdateHighlights = {
      ...data,
      version: "2.0.0-rc.4981855505301",
      build: "4981855505301",
      fromVersion: "2.0.0-rc.4981000000001",
      fromBuild: "4981000000001",
      changelog: { from: "2.0.0-rc.4981000000001", to: "2.0.0-rc.4981855505301" },
    };
    const cardHost = await mount(
      <UpdatedCard
        data={rcData}
        strings={strings}
        actions={{ openChangelog: () => undefined, dismiss: () => undefined }}
        closeButton={false}
        decoration={null}
      />,
    );
    expect(cardHost.querySelector(".wn-card-title")?.textContent).toBe("Updated to 2.0.0 RC");
    expect(cardHost.querySelector(".wn-card-title .wn-copy-version")?.getAttribute("aria-label")).toContain(
      "2.0.0-rc.4981855505301",
    );

    const notesHost = await mount(
      <UpdatedNotes data={rcData} strings={strings} actions={{ openChangelog: () => undefined }} mode="beside" />,
    );
    expect(notesHost.querySelector(".wn-notes-title")?.textContent).toBe("Updated to 2.0.0 RC");
    expect(notesHost.querySelector(".wn-notes-version button")?.textContent).toBe("2.0.0 rc 4981855");
  });

  test("UpdatedNotes renders nothing when RC or Stable has no preview entries and no rollback target", async () => {
    const { UpdatedNotes } = await import("../src/pages/changelog/UpdatedNotes");
    const { createStrings } = await import("../src/pages/shared/i18n");
    const table = (await import("../src/pages/changelog/generated/strings.json")).default;
    const strings = createStrings(table);

    const rcEmpty: UpdateHighlights = {
      version: "2.0.0-rc.4981855505301",
      build: "4981855505301",
      fromVersion: "2.0.0-rc.4981000000001",
      fromBuild: "4981000000001",
      source: "appcast",
      language: "en",
      items: [
        {
          id: "appcast-0",
          title: "No product PRs merged since the previous published build.",
          summary: null,
          category: "improved",
        },
      ],
      moreCount: 0,
      changelog: { from: "2.0.0-rc.4981000000001", to: "2.0.0-rc.4981855505301" },
    };
    const rcHost = await mount(
      <UpdatedNotes
        data={rcEmpty}
        strings={strings}
        actions={{ openChangelog: () => undefined, goBack: async () => null, builds: async () => [] }}
        mode="beside"
      />,
    );
    expect(rcHost.querySelector(".wn-notes")).toBeNull();

    const stableEmpty: UpdateHighlights = {
      version: "2.0.0",
      build: "117",
      fromVersion: "1.9.0",
      fromBuild: "100",
      source: "none",
      language: "en",
      items: [],
      moreCount: 0,
      changelog: { from: "1.9.0", to: "2.0.0" },
    };
    const stableHost = await mount(
      <UpdatedNotes
        data={stableEmpty}
        strings={strings}
        actions={{ openChangelog: () => undefined, goBack: async () => null, builds: async () => [] }}
        mode="beside"
      />,
    );
    expect(stableHost.querySelector(".wn-notes")).toBeNull();

    // When a rollback target is offered, the popover still renders without an empty scroller.
    const withGoBack: UpdateHighlights = {
      ...rcEmpty,
      goBack: { build: "4981000000001", label: "2.0.0 rc 4981000", kept: true, title: "Go back to 2.0.0 rc 4981000" },
    };
    const goBackHost = await mount(
      <UpdatedNotes
        data={withGoBack}
        strings={strings}
        actions={{ openChangelog: () => undefined, goBack: async () => null, builds: async () => [] }}
        mode="beside"
      />,
    );
    expect(goBackHost.querySelector(".wn-notes")).not.toBeNull();
    expect(goBackHost.querySelector(".wn-notes-scroll")).toBeNull();
    expect(goBackHost.querySelector(".wn-goback")).not.toBeNull();
  });

  test("updated-notes surface reports height 0 when empty and full scrollHeight when parked at 1px", async () => {
    const { mountUpdateSurface, SurfaceOps } = await import("../src/pages/changelog/surface");
    const sizes: Array<{ height: number; width: number }> = [];
    const emptyRc: UpdateHighlights = {
      version: "2.0.0-rc.4981855505301",
      build: "4981855505301",
      fromVersion: "2.0.0-rc.4981000000001",
      fromBuild: "4981000000001",
      source: "none",
      language: "en",
      items: [],
      moreCount: 0,
      changelog: { from: "2.0.0-rc.4981000000001", to: "2.0.0-rc.4981855505301" },
    };
    const withGoBack: UpdateHighlights = {
      ...emptyRc,
      goBack: { build: "4981000000001", label: "2.0.0 rc 4981000", kept: true, title: "Go back to 2.0.0 rc 4981000" },
    };
    let pushUpdate: ((value: UpdateHighlights | null) => void) | undefined;
    const client = {
      call: async (op: string, params?: unknown) => {
        if (op === SurfaceOps.get) return emptyRc;
        if (op === SurfaceOps.size) {
          sizes.push(params as { height: number; width: number });
          return null;
        }
        if (op === "cmux.changelog.list") return { builds: [] };
        return null;
      },
      subscribe: async (stream: string, onEvent: (value: unknown) => void) => {
        if (stream === SurfaceOps.stream) pushUpdate = onEvent as (value: UpdateHighlights | null) => void;
        return () => undefined;
      },
    };
    const surfaceRoot = dom.window.document.createElement("div");
    dom.window.document.body.append(surfaceRoot);
    // Simulate the parked 1px viewport where max-height: 100vh clamps root to 16px padding while .wn-notes scrollHeight is 104px.
    surfaceRoot.getBoundingClientRect = () =>
      ({
        height: surfaceRoot.querySelector(".wn-notes") ? 16 : 0,
        width: 340,
        top: 0,
        left: 0,
        right: 340,
        bottom: 16,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    const prevDesc = Object.getOwnPropertyDescriptor(dom.window.HTMLElement.prototype, "scrollHeight");
    Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList.contains("wn-notes")) return 104;
        if (this.classList.contains("wn-preview-body")) return 120;
        return 0;
      },
    });
    try {
      await act(async () => {
        mountUpdateSurface(surfaceRoot, "updated-notes", client as never);
        await new Promise((resolve) => setTimeout(resolve, 25));
      });
      expect(sizes.at(-1)).toEqual({ height: 0, width: 0 });
      await act(async () => {
        pushUpdate?.(withGoBack);
        await new Promise((resolve) => setTimeout(resolve, 25));
      });
      expect(sizes.at(-1)).toEqual({ height: 104, width: 0 });
    } finally {
      if (prevDesc) Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", prevDesc);
      surfaceRoot.remove();
    }
  });
});
