import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";
import { translate } from "./i18n";

const { FolderPopover } = await importWithDom(() => import("./FolderPopover"));
let root: Root | undefined;
let dom: JSDOM | undefined;
const scope = globalThis as Record<string, unknown>;
let saved: [string, boolean, unknown][] = [];

afterEach(async () => {
  if (root) await act(async () => root?.unmount());
  await teardownDom(saved, { window: dom?.window, scope });
  root = undefined;
  dom = undefined;
  saved = [];
});

async function openPicker(
  top: number,
  folders: { id: string; label: string; repo?: { root: string; top?: string; name: string; branch?: string } }[] = [
    { id: "/projects/cmux", label: "cmux" },
  ],
  props: Partial<React.ComponentProps<typeof FolderPopover>> = {},
) {
  dom = new JSDOM("<!doctype html><main></main>", { url: "http://localhost/", pretendToBeVisual: true });
  const { window } = dom;
  const globals = {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    Element: window.Element,
    Node: window.Node,
    DOMRect: window.DOMRect,
    MutationObserver: window.MutationObserver,
    getComputedStyle: window.getComputedStyle.bind(window),
    localStorage: window.localStorage,
    requestAnimationFrame: window.requestAnimationFrame.bind(window),
    cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, globals);
  const mount = window.document.querySelector("main")!;
  root = createRoot(mount);
  await act(async () =>
    root?.render(
      <FolderPopover
        label="Project"
        menu="Location"
        face="Project"
        folders={folders}
        onPick={() => {}}
        onBrowse={() => {}}
        {...props}
      />,
    ),
  );
  mount.querySelector("span.acpmux-location-picker")!.getBoundingClientRect = () =>
    new window.DOMRect(100, top, 70, 20);
  const click = () => act(async () => mount.querySelector("button")!.click());
  await click();
  const popup = () => window.document.querySelector<HTMLElement>(".acpmux-folder-popover")!;
  return { window, click, popup };
}

test("expanding a repository's worktrees keeps the menu's width", async () => {
  const root = "/projects/cmux";
  const lane = `${root}/worktrees/a-very-long-worktree-name-for-the-width`;
  const { window, popup } = await openPicker(660, [
    { id: root, label: "cmux", repo: { root, top: root, name: "cmux", branch: "main" } },
    {
      id: lane,
      label: "lane",
      repo: { root, top: lane, name: "cmux", branch: "a-very-long-worktree-name-for-the-width" },
    },
    // Same-length names: which of them the estimate keeps must not change when the repository opens.
    ...["one", "two", "six", "ten", "pen", "hen", "den"].map((name) => ({
      id: `${root}/worktrees/${name}`,
      label: name,
      repo: { root, top: `${root}/worktrees/${name}`, name: "cmux", branch: name },
    })),
  ]);
  const measured = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-folder-fit > span")].map((line) => line.dataset.text);
  const closed = measured();
  expect(closed.some((text) => text?.includes("a-very-long-worktree-name"))).toBe(true);
  const disclosure = popup().querySelector<HTMLElement>(".acpmux-location-worktrees")!;
  await act(async () => disclosure.dispatchEvent(new window.MouseEvent("click", { bubbles: true })));
  expect(popup().querySelector("[data-worktree]")).not.toBeNull();
  expect(measured()).toEqual(closed);
});

test("a worktree count click holds the menu's height until the pointer leaves", async () => {
  const root = "/projects/cmux";
  const lane = `${root}/worktrees/lane`;
  const { window, popup } = await openPicker(660, [
    { id: root, label: "cmux", repo: { root, top: root, name: "cmux", branch: "main" } },
    { id: lane, label: "lane", repo: { root, top: lane, name: "cmux", branch: "lane" } },
  ]);
  const held = () => popup().style.getPropertyValue("--acpmux-folder-held-height");
  popup().getBoundingClientRect = () => new window.DOMRect(100, 400, 300, 180);
  expect(held()).toBe("");
  const count = () => popup().querySelector<HTMLElement>(".acpmux-location-worktrees")!;
  await act(async () => count().dispatchEvent(new window.MouseEvent("click", { bubbles: true })));
  expect(popup().querySelector("[data-worktree]")).not.toBeNull();
  expect(held()).toBe("180px");
  // Closing them again keeps the same height: the rows under the pointer do not move.
  popup().getBoundingClientRect = () => new window.DOMRect(100, 380, 300, 200);
  await act(async () => count().dispatchEvent(new window.MouseEvent("click", { bubbles: true })));
  expect(popup().querySelector("[data-worktree]")).toBeNull();
  expect(held()).toBe("180px");
  await act(async () => popup().dispatchEvent(new window.MouseEvent("pointerleave")));
  expect(held()).toBe("");
});

async function typePath(window: JSDOM["window"], popup: () => HTMLElement, text: string) {
  const input = popup().querySelector<HTMLInputElement>("input")!;
  const setValue = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!;
  await act(async () => {
    setValue.call(input, text);
    input.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}

test("Cloud picked for a chat from this Mac offers a typed path of this Mac (macPaths); a machine's list does not", async () => {
  const path = "/Users/cmux/start-matrix-small";
  const thisMac = await openPicker(300, undefined, { sources: { cloudFolders: [] }, macPaths: true });
  await typePath(thisMac.window, thisMac.popup, path);
  expect(thisMac.popup().querySelector("[data-use-path]")?.textContent).toContain(path);
  await act(async () => root?.unmount());
  root = undefined;
  const machine = await openPicker(300, undefined, { sources: { cloudFolders: [] } });
  await typePath(machine.window, machine.popup, path);
  expect(machine.popup().querySelector("[data-use-path]")).toBeNull();
});

// #55182 drew every folder row of this Mac with a plain folder, while the chip above it drew the
// project's own icon (ProjectBadge). A repository's row draws the same badge as the chip.
test("a folder row of this Mac draws the project's badge, as the chip does", async () => {
  const root = "/projects/cmux";
  const { popup } = await openPicker(660, [
    { id: root, label: "cmux", repo: { root, top: root, name: "cmux-workspace", branch: "main" } },
    { id: "/projects/site", label: "site" },
  ]);
  const rows = [...popup().querySelectorAll<HTMLElement>(".acpmux-location-row[title]")];
  expect(rows.map((row) => row.title)).toEqual([root, "/projects/site"]);
  for (const row of rows) {
    expect(row.querySelector(".acpmux-project-badge")).not.toBeNull();
    expect(row.querySelector('[data-icon="folder"]')).toBeNull();
  }
  expect(rows[0]!.querySelector(".acpmux-menu-label")?.textContent).toBe("cmux-workspace");
});

// cmux#74463 (Austin, 2026-12-04): the folder menu lists Cloud's environments, the team's, and switching teams lists
// the other team's. No chip of their own.
test("Cloud's folder menu lists the team's environments and its teams; picking each sends it", async () => {
  const picked: string[] = [];
  const teams: string[] = [];
  const { popup } = await openPicker(300, undefined, {
    sources: {
      cloudFolders: [],
      environments: {
        rows: [
          { id: "env_default", name: "Default", auto: true },
          { id: "env_web", name: "web", auto: false },
        ],
        current: "auto",
        onPick: (id) => picked.push(id),
        teams: {
          rows: [
            { id: "team_me", name: "Personal", personal: true, active: true },
            { id: "team_acme", name: "Acme", personal: false, active: false },
          ],
          current: "team_me",
          onPick: (id) => teams.push(id),
        },
      },
    },
  });
  const environmentRows = () => [...popup().querySelectorAll<HTMLElement>("[data-cloud-environment]")];
  const teamRows = () => [...popup().querySelectorAll<HTMLElement>("[data-cloud-team]")];
  expect(environmentRows().map((row) => row.textContent)).toEqual(["Default", "web"]);
  // Auto checks the team's Default; the list is headed Environment, then Team.
  expect(environmentRows()[0]!.dataset.current).toBe("");
  expect(environmentRows()[1]!.dataset.current).toBeUndefined();
  expect(environmentRows()[0]!.dataset.section).toBe(translate("composer.environment"));
  expect(teamRows().map((row) => row.textContent)).toEqual(["Personal", "Acme"]);
  expect(teamRows()[0]!.dataset.section).toBe(translate("cloudOptions.team"));
  const option = (row: HTMLElement) => row.closest<HTMLElement>('[role="option"]') ?? row;
  // Another team keeps the menu open on its environments.
  await act(async () => option(teamRows()[1]!).click());
  expect(teams).toEqual(["team_acme"]);
  expect(popup()).not.toBeNull();
  await act(async () => option(environmentRows()[1]!).click());
  expect(picked).toEqual(["env_web"]);
});

test("Cloud's folder menu names no team with one team", async () => {
  const { popup } = await openPicker(300, undefined, {
    sources: {
      cloudFolders: [],
      environments: { rows: [{ id: "env_web", name: "web", auto: false }], current: "env_web", onPick: () => {} },
    },
  });
  expect(popup().querySelector("[data-cloud-team]")).toBeNull();
  expect(popup().querySelector("[data-cloud-environment='env_web']")?.getAttribute("data-current")).toBe("");
});

test("a folder menu with no environments source lists none", async () => {
  const { popup } = await openPicker(300, undefined, { sources: { cloudFolders: [] } });
  expect(popup().querySelector("[data-cloud-environment]")).toBeNull();
});
