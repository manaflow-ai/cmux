// A Diff tab came back from a relaunch as a bare "Open a repository" (#76283): the host now says
// why in its `{pick: true}` config (`lost`), and the empty state shows it in place of the generic
// title, above the recents and the folder chooser. A chat's own changes that were not kept say how
// to see them again; the tab can still open a repository instead.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { PageClient } from "../src/pages/shared/pageClient";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "customElements",
  "Node",
  "Element",
  "getComputedStyle",
  "localStorage",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    customElements: window.customElements,
    Node: window.Node,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    localStorage: window.localStorage,
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
});

afterAll(async () => {
  await teardownDom(saved, { scope });
});

/** Renders the empty state for the host's config `config`, as the diff surface does; the calls it made. */
async function renderPick(config: unknown) {
  const { createRoot } = await import("react-dom/client");
  const { DiffEmptyState } = await import("../src/viewer-empty/DiffEmptyState");
  const { parseDiffLost, diffConfigNeedsPick } = await import("../src/viewer-empty/ops");
  const { viewerEmptyStrings } = await import("../src/viewer-empty/strings");
  const { createDiffViewerLabelResolver } = await import("../src/labels");
  expect(diffConfigNeedsPick(config)).toBe(true);
  const calls: string[] = [];
  const client: PageClient = {
    call: async <R,>(op: string): Promise<R> => {
      calls.push(op);
      return (
        op === "cmux.diff.recents"
          ? {
              home: "/Users/demo",
              items: [{ path: "/Users/demo/manaflow/cmuxterm-hq", name: "cmuxterm-hq", openedAt: 1, branch: "main" }],
            }
          : null
      ) as R;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <DiffEmptyState
        client={client}
        strings={viewerEmptyStrings(["en"])}
        label={createDiffViewerLabelResolver(undefined, { language: "en" })}
        lost={parseDiffLost(config)}
        onOpened={() => {}}
        now={2}
      />,
    ),
  );
  await act(async () => {});
  const text = (selector: string) => document.querySelector(selector)?.textContent ?? null;
  return {
    title: text(".ve-title"),
    detail: text(".ve-detail"),
    choose: [...document.querySelectorAll("button")].some((button) => button.textContent === "Choose Folder…"),
    recents: document.querySelectorAll(".ve-recent").length,
    calls,
  };
}

test("a restored tab whose worktree was removed says the repository is gone, then offers the recents", async () => {
  const shown = await renderPick({
    pick: true,
    lost: { kind: "missing", path: "/Users/demo/manaflow/cmuxterm-hq-worktrees/feat-old-branch" },
  });
  expect(shown.title).toBe("Repository not found");
  expect(shown.detail).toContain("~/manaflow/cmuxterm-hq-worktrees/feat-old-branch");
  expect(shown.choose).toBe(true);
  expect(shown.recents).toBe(1);
});

test("a restored remote chat's tab names the machine it can no longer reach", async () => {
  const shown = await renderPick({
    pick: true,
    lost: { kind: "machine", path: "/home/cmux/project", machine: "studio" },
  });
  expect(shown.title).toBe("Machine not available");
  expect(shown.detail).toContain("“studio”");
  expect(shown.detail).toContain("project");
});

test("a chat's changes that were not kept say how to see them again, and still offer a repository", async () => {
  const shown = await renderPick({ pick: true, lost: { kind: "chatPatch", path: "notes" } });
  expect(shown.title).toBe("Chat changes not kept");
  expect(shown.detail).toBe("Open Changes in the chat again to see them.");
  expect(shown.choose).toBe(true);
  expect(shown.calls).toContain("cmux.diff.recents");
});

test("a tab that came back with no record says it lost track; a tab that never had one keeps the plain title", async () => {
  const lost = await renderPick({ pick: true, lost: { kind: "unknown" } });
  expect(lost.title).toBe("Open a repository");
  expect(lost.detail).toBe("This tab lost track of its repository. Choose one to compare.");
  act(() => root?.unmount());
  root = undefined;
  const plain = await renderPick({ pick: true });
  expect(plain.title).toBe("Open a repository");
  expect(plain.detail).toBeNull();
  expect(plain.choose).toBe(true);
});

test("an unknown lost kind is ignored, never shown as an error", async () => {
  const { parseDiffLost } = await import("../src/viewer-empty/ops");
  expect(parseDiffLost({ pick: true, lost: { kind: "later" } })).toBeNull();
  expect(parseDiffLost({ pick: true, lost: "gone" })).toBeNull();
  expect(parseDiffLost({ pick: true, lost: { kind: "missing", path: "" } })).toEqual({ kind: "missing" });
});
