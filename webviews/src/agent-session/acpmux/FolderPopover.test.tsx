import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { teardownDom } from "../../../test/support/domTeardown";
import { importWithDom } from "../../../test/support/importWithDom";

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
  // A test that opens a second picker first restores the globals the first one replaced (leakDetector).
  if (root) await act(async () => root?.unmount());
  if (dom) await teardownDom(saved, { window: dom.window, scope });
  root = undefined;
  saved = [];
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

// Cloud picked on this Mac, with only one folder listed (a fresh app's list): Add project still reaches the rest of
// this Mac's disk. Before, its sources were GitHub, a Cloud machine's folders and a Git URL, and no local folder.
async function addProjectSources(window: JSDOM["window"], popup: () => HTMLElement) {
  const item = [...popup().querySelectorAll<HTMLElement>(".acpmux-menu-item")].find((row) =>
    row.textContent?.includes("Add project"),
  )!;
  await act(async () => item.click());
  return [...window.document.querySelectorAll<HTMLElement>("[data-source]")].map((row) => row.dataset.source);
}

test("Add project with Cloud picked on this Mac offers Folder on this Mac, which opens the panel", async () => {
  let browsed = 0;
  const { window, popup } = await openPicker(300, undefined, {
    sources: { cloudFolders: [] },
    macPaths: true,
    onBrowse: () => void (browsed += 1),
  });
  expect(await addProjectSources(window, popup)).toEqual(["browse", "folders", "url"]);
  await act(async () => window.document.querySelector<HTMLElement>('[data-source="browse"]')!.click());
  await act(async () => Promise.resolve());
  expect(browsed).toBe(1);
});

test("Add project on a Cloud machine's own menu offers no folder of this Mac", async () => {
  const { window, popup } = await openPicker(300, undefined, { sources: { cloudFolders: [] }, onBrowse: undefined });
  expect(await addProjectSources(window, popup)).toEqual(["folders", "url"]);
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

// The Cloud folders chats worked in last list among the recents, newest first, each naming its machine (Austin,
// 2026-12-07: a repo used in a Cloud chat was missing from "my recents"). Only the newest five: with many Cloud chats
// the rest stay under their machines' headings after the list, so This Mac's projects stay in view.
test("the Cloud folders used last join the recents; older ones stay under their machines", async () => {
  const cloudFolders = [
    ...[1, 2, 3, 4, 5, 6].map((n) => ({
      id: `/home/cmux/work/repo-${n}`,
      label: `repo-${n}`,
      peer: n % 2 ? "m-a" : "m-b",
      machine: n % 2 ? "cloud-chats-2" : "cloud-chats-5",
      at: n * 1_000,
    })),
    { id: "/home/cmux/work/never", label: "never", peer: "m-a", machine: "cloud-chats-2" },
  ];
  const { popup } = await openPicker(300, [{ id: "/projects/cmux", label: "cmux" }], {
    sources: { cloudFolders },
    macPaths: true,
  });
  const rows = [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-location-row")];
  const labels = rows.map((row) => row.querySelector(".acpmux-menu-label")?.textContent);
  expect(labels.slice(0, 7)).toEqual(["repo-6", "repo-5", "repo-4", "repo-3", "repo-2", "cmux", "repo-1"]);
  expect(labels).toContain("never");
  // A recent Cloud folder names its machine and takes no heading; the older ones are headed by machine.
  const recent = rows[0]!;
  expect(recent.querySelector(".acpmux-menu-description")?.textContent).toBe("cloud-chats-5");
  expect(recent.hasAttribute("data-section")).toBe(false);
  expect(rows[6]!.getAttribute("data-section")).toBe("cloud-chats-2");
  expect(rows[6]!.querySelector(".acpmux-menu-description")?.textContent).toBe("/home/cmux/work/repo-1");
});

async function pressKey(window: JSDOM["window"], popup: () => HTMLElement, key: string) {
  const input = popup().querySelector<HTMLInputElement>("input")!;
  await act(async () => {
    input.dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
  });
}

async function waitForRows(check: () => boolean) {
  const deadline = Date.now() + 1_000;
  while (!check() && Date.now() < deadline) {
    await act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));
  }
}

test("typing / lists root subdirectories, never offers Use /, and Return on Users steps into it", async () => {
  const picked: string[] = [];
  const asked: string[] = [];
  const { window, popup } = await openPicker(
    660,
    [
      { id: "/Users/lawrence/fun/cmuxterm-hq", label: "cmuxterm-hq" },
      { id: "/Users/lawrence/fun/multibash", label: "multibash" },
    ],
    {
      current: "/Users/lawrence/fun/cmuxterm-hq",
      onPick: (cwd) => picked.push(cwd),
      completeFolder: async (path) => {
        asked.push(path);
        if (path === "/") return ["Applications", "tmp", "Users"];
        return path === "/Users" ? ["lawrence", "Shared"] : [];
      },
    },
  );
  await typePath(window, popup, "/");
  const rowLabels = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-menu-label")].map(
      (node) => node.textContent,
    );
  const field = () => popup().querySelector<HTMLInputElement>("input")!;
  // The host refuses `/` as a chat folder: no `Use /` row, only the root's folders, never buried under nested projects.
  expect(rowLabels()).toEqual(["Users"]);
  await waitForRows(() => rowLabels().includes("Applications"));
  expect(asked).toEqual(["/"]);
  expect(rowLabels()).toEqual(["Applications", "tmp", "Users"]);
  expect(popup().querySelector("[data-use-path]")).toBeNull();
  // Tab steps into the first child.
  await pressKey(window, popup, "Tab");
  expect(field().value).toBe("/Applications/");
  // `/Users` is refused too: Return on it steps into it instead of picking it.
  await typePath(window, popup, "/Us");
  expect(rowLabels()).toEqual(["Users", "Use /Us"]);
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual([]);
  expect(field().value).toBe("/Users/");
  await waitForRows(() => rowLabels().includes("Shared"));
  expect(rowLabels()).toEqual(["lawrence", "Shared"]);
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual(["/Users/lawrence"]);
});

test("a path typed in another case lists children in the folders' own case", async () => {
  const picked: string[] = [];
  const { window, popup } = await openPicker(
    660,
    [{ id: "/Users/lawrence/fun/cmuxterm-hq", label: "cmuxterm-hq" }],
    {
      onPick: (cwd) => picked.push(cwd),
      completeFolder: async (path) => (path.toLowerCase() === "/users/lawrence" ? ["code", "fun"] : []),
    },
  );
  const rowLabels = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-menu-label")].map(
      (node) => node.textContent,
    );
  await typePath(window, popup, "/users/lawrence/c");
  await waitForRows(() => rowLabels().includes("code"));
  expect(rowLabels()).toEqual(["code", "Use /users/lawrence/c"]);
  expect(popup().querySelector<HTMLElement>("[data-directory]")!.dataset.path).toBe("/Users/lawrence/code");
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual(["/Users/lawrence/code"]);
});

test("typing a partial directory completes into it on Tab and picks a child on Enter", async () => {
  const picked: string[] = [];
  const asked: string[] = [];
  const listings: Record<string, string[]> = {
    "/": ["Applications", "Users", "tmp"],
    "/Users": ["Shared", "lawrence"],
    "/Users/lawrence": ["code", "fun"],
  };
  const { window, popup } = await openPicker(
    660,
    [{ id: "/Users/lawrence/fun/cmuxterm-hq", label: "cmuxterm-hq" }],
    {
      onPick: (cwd) => picked.push(cwd),
      completeFolder: async (path) => {
        asked.push(path);
        return listings[path] ?? [];
      },
    },
  );
  const rowLabels = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-menu-label")].map(
      (node) => node.textContent,
    );
  await typePath(window, popup, "/u");
  expect(rowLabels()).toEqual(["Users", "Use /u"]);
  await pressKey(window, popup, "Tab");
  expect(popup().querySelector<HTMLInputElement>("input")!.value).toBe("/Users/");
  await waitForRows(() => rowLabels().includes("Shared"));
  expect(asked).toContain("/Users");
  expect(rowLabels()).toEqual(["lawrence", "Shared"]);
  await typePath(window, popup, "/Users/lawrence/f");
  await waitForRows(() => rowLabels().includes("fun"));
  expect(rowLabels()).toEqual(["fun", "Use /Users/lawrence/f"]);
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual(["/Users/lawrence/fun"]);
});

test("typing ~ and ~/ completes home subdirectories while keeping ~ on Tab", async () => {
  const picked: string[] = [];
  const asked: string[] = [];
  const { window, popup } = await openPicker(
    660,
    [{ id: "/Users/lawrence/fun", label: "fun" }],
    {
      onPick: (cwd) => picked.push(cwd),
      completeFolder: async (path) => {
        asked.push(path);
        return path === "/Users/lawrence" ? ["code", "fun"] : [];
      },
    },
  );
  const rowLabels = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-menu-label")].map(
      (node) => node.textContent,
    );
  await typePath(window, popup, "~");
  await waitForRows(() => rowLabels().includes("code"));
  expect(asked).toEqual(["/Users/lawrence"]);
  expect(rowLabels()).toEqual(["Use ~", "code", "fun"]);
  await pressKey(window, popup, "Tab");
  expect(popup().querySelector<HTMLInputElement>("input")!.value).toBe("~/");
  // With `Use ~` already in the field, Tab steps into the first child as a shell does.
  await waitForRows(() => rowLabels().includes("code"));
  expect(rowLabels()).toEqual(["Use ~", "code", "fun"]);
  await pressKey(window, popup, "Tab");
  expect(popup().querySelector<HTMLInputElement>("input")!.value).toBe("~/code/");
  await typePath(window, popup, "~//fun");
  expect(rowLabels()).toEqual(["fun"]);
  // Known project rows keep their project badge in path mode.
  expect(popup().querySelector("[data-directory] .acpmux-project-badge")).not.toBeNull();
  await pressKey(window, popup, "Tab");
  expect(popup().querySelector<HTMLInputElement>("input")!.value).toBe("~/fun/");
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual(["/Users/lawrence/fun"]);
});

test("remote folder popover stays case-sensitive and never asks this Mac's disk when typing /", async () => {
  const asked: string[] = [];
  const picked: string[] = [];
  const { window, popup } = await openPicker(
    660,
    [{ id: "/home/dev/App", label: "App" }],
    {
      remote: true,
      onPick: (cwd) => picked.push(cwd),
      completeFolder: async (path) => {
        asked.push(path);
        return ["Users"];
      },
    },
  );
  const rowLabels = () =>
    [...popup().querySelectorAll<HTMLElement>(".acpmux-location-folders .acpmux-menu-label")].map(
      (node) => node.textContent,
    );
  await typePath(window, popup, "/");
  // fixed-wait: wait past FOLDER_LIST_SETTLE_MS (60ms) to verify remote path typing never queries folder.complete
  await act(async () => void (await new Promise((resolve) => setTimeout(resolve, 90))));
  expect(asked).toEqual([]);
  expect(rowLabels()).toEqual(["home"]);
  await typePath(window, popup, "/home/dev/app");
  expect(rowLabels()).toEqual(["Use /home/dev/app"]);
  await pressKey(window, popup, "Enter");
  expect(picked).toEqual(["/home/dev/app"]);
});
