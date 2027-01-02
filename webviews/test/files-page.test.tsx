// The Files page (cx-p4rt) through its host ops (`cmux.files.*`, the mock host): the tree lists the
// chat's folder, folders first, and is driven from the keyboard alone. Down and Up move, Right opens a
// folder and then steps into it, typing selects by name, Return opens a file in the editor, Left steps
// to the parent and then closes it.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { installVirtualSizes } from "./support/virtualSizes";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "customElements",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  // pretendToBeVisual: the windowed tree (TanStack Virtual) schedules its measures by frame.
  const { window } = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
  window.HTMLElement.prototype.scrollIntoView = () => {};
  // The tree is windowed: give it a viewport and its rows a height, as a browser would.
  installVirtualSizes(window, (element) => (element.classList.contains("fv-tree") ? 600 : 29));
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    Node: window.Node,
    Element: window.Element,
    HTMLElement: window.HTMLElement,
    // The file icons' sprite comes from @pierre/trees, which registers its element on import.
    customElements: window.customElements,
    requestAnimationFrame: window.requestAnimationFrame.bind(window),
    cancelAnimationFrame: window.cancelAnimationFrame.bind(window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  host = window.document.getElementById("root")!;
});

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

test("the Files tree walks and opens from the keyboard", async () => {
  const { createRoot } = await import("react-dom/client");
  const { FilesPage } = await import("../src/pages/files/FilesPage");
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider } = await import("../src/pages/files/mockProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const table = (await import("../src/pages/files/generated/strings.json")).default;
  const provider = new MockFilesProvider();
  const store = new FilesStore(provider);
  root = createRoot(host);
  act(() => root!.render(<FilesPage store={store} strings={createStrings(table)} />));
  await act(() => store.start());

  const rows = () => [...host.querySelectorAll('[role="treeitem"]')].map((row) => row.textContent);
  const selected = () => host.querySelector('[role="treeitem"][aria-selected="true"]')?.textContent;
  const tree = host.querySelector<HTMLElement>('[role="tree"]')!;
  const press = async (key: string) => {
    const KeyboardEvent = host.ownerDocument.defaultView!.KeyboardEvent;
    await act(
      async () => void tree.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true })),
    );
  };

  expect(host.querySelector(".fv-sb-root")?.textContent).toBe("app");
  expect(rows()).toEqual([".github", "docs", "src", ".gitignore", "package.json", "README.md", "tsconfig.json"]);

  await press("ArrowDown");
  expect(selected()).toBe(".github");
  await press("ArrowDown");
  await press("ArrowDown");
  expect(selected()).toBe("src");
  await press("ArrowRight");
  expect(rows()).toEqual([
    ".github",
    "docs",
    "src",
    "components",
    "main.ts",
    "store.ts",
    ".gitignore",
    "package.json",
    "README.md",
    "tsconfig.json",
  ]);
  expect(host.querySelector('[aria-expanded="true"]')?.textContent).toBe("src");
  await press("ArrowRight");
  expect(selected()).toBe("components");
  await press("m");
  expect(selected()).toBe("main.ts");
  await press("Enter");
  expect(store.getSnapshot().activeFile?.path).toBe("src/main.ts");

  await press("ArrowLeft");
  expect(selected()).toBe("src");
  await press("ArrowLeft");
  expect(rows()).toEqual([".github", "docs", "src", ".gitignore", "package.json", "README.md", "tsconfig.json"]);
  await press("End");
  expect(selected()).toBe("tsconfig.json");
});

test("preserves unsaved drafts across navigation and keeps editor open on save error", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { FilesOps } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { pageError } = await import("../src/pages/shared/pageClient");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  let failSave = false;
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.save && failSave) throw pageError("cmux.files.open_failed", "File changed on disk.");
    return baseCall(op, params);
  }) as typeof provider.call;
  const store = new FilesStore(provider);
  await store.start();

  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  store.setDraft("# edited draft");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);

  // Clicking the active file again must not wipe unsaved edits.
  store.openFile("README.md");
  expect(store.getSnapshot().activeFile?.text).toBe("# edited draft");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);

  // Switching to Home and another file preserves the draft when returning.
  store.goHome();
  expect(store.getSnapshot().activeFile).toBeNull();
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.text).toBe("# edited draft");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);

  // Save failures surface in notice without replacing the editor with an error screen.
  failSave = true;
  await store.saveActive();
  expect(store.getSnapshot().notice).toBe("File changed on disk.");
  expect(store.getSnapshot().activeFile?.error).toBeUndefined();
  expect(store.getSnapshot().activeFile?.text).toBe("# edited draft");
});

test("the Files tree keeps up with its folder", async () => {
  const { createRoot } = await import("react-dom/client");
  const { FilesPage } = await import("../src/pages/files/FilesPage");
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const table = (await import("../src/pages/files/generated/strings.json")).default;
  const strings = createStrings(table);
  const files = structuredClone(sampleTree);
  const provider = new MockFilesProvider(files);
  const store = new FilesStore(provider);
  act(() => root?.unmount());
  root = createRoot(host);
  act(() => root!.render(<FilesPage store={store} strings={strings} />));
  await act(() => store.start());

  const rows = () => [...host.querySelectorAll('[role="treeitem"]')].map((row) => row.textContent);

  await act(async () => store.expand("src"));
  expect(rows().slice(2, 6)).toEqual(["src", "components", "main.ts", "store.ts"]);

  // Once the listing is complete again, a deleted selection falls back to its folder.
  await act(async () => store.select("src/main.ts"));
  delete files.src!["main.ts"];
  await act(() => store.refresh());
  expect(store.getSnapshot().selected).toBe("src");

  files.src!["main.ts"] = null;
  delete files.src;
  await act(() => store.refresh());
  expect(rows()).not.toContain("components");
  files.src = { "index.ts": null };
  await act(() => store.refresh());
  expect(rows().slice(0, 4)).toEqual([".github", "docs", "src", ".gitignore"]);
  expect(host.querySelector('[aria-expanded="true"]')).toBeNull();

  const hostless = new FilesStore(null);
  act(() => root!.render(<FilesPage key="no-host" store={hostless} strings={strings} />));
  await act(() => hostless.start());
  expect(host.textContent).toBe(strings.t("files.page.unavailable"));
});

test("keeps selection when a truncated listing omits an entry", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const files = structuredClone(sampleTree);
  const provider = new MockFilesProvider(files);
  const store = new FilesStore(provider);

  await store.start();
  store.expand("src");
  await store.refresh();
  store.select("src/main.ts");
  provider.truncated.add("src");
  delete files.src!["main.ts"];

  await store.refresh();

  expect(store.getSnapshot().selected).toBe("src/main.ts");
});

test("keeps a folder's state when a complete listing still holds a file of that name", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const files = structuredClone(sampleTree);
  const store = new FilesStore(new MockFilesProvider(files));

  await store.start();
  store.expand("src");
  await store.refresh();
  store.select("src/main.ts");
  files.src!["components"] = null;

  await store.refresh();

  const snapshot = store.getSnapshot();
  expect(snapshot.selected).toBe("src/main.ts");
  expect(snapshot.rows.find((row) => row.path === "src/components")?.kind).toBe("file");
});

test("ignores stale open failures across navigation, collapse, and retry", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { FilesOps } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { pageError } = await import("../src/pages/shared/pageClient");
  const files = structuredClone(sampleTree);
  const provider = new MockFilesProvider(files);
  const baseCall = provider.call.bind(provider);
  const pending: Array<{ resolve: () => void; reject: (error: Error) => void }> = [];
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.open) {
      return new Promise<undefined>((resolve, reject) => pending.push({ resolve: () => resolve(undefined), reject }));
    }
    return baseCall(op, params);
  }) as typeof provider.call;
  const settle = (reject: boolean, message = "gone") => {
    const attempt = pending.shift()!;
    // The file tree's owner words an open failure for the person (FileTreeStrings), so the
    // notice shows it and this test can tell which failure landed.
    if (reject) attempt.reject(pageError("cmux.files.open_failed", message));
    else attempt.resolve();
  };
  const store = new FilesStore(provider);

  await store.start();
  store.expand("src");
  await store.refresh();
  store.select("src/main.ts");
  const a1 = store.open("src/main.ts");
  store.select("src/store.ts");
  const b = store.open("src/store.ts");
  store.select("src/main.ts");
  const a2 = store.open("src/main.ts");
  settle(true, "old A");
  settle(false);
  settle(false);
  await Promise.all([a1, b, a2]);
  expect(store.getSnapshot().notice).toBeUndefined();

  const current = store.open("src/main.ts");
  expect(store.getSnapshot().notice).toBeUndefined();
  settle(true, "current A");
  await current;
  expect(store.getSnapshot().notice).toBe("current A");
  const retry = store.open("src/main.ts");
  expect(store.getSnapshot().notice).toBeUndefined();
  settle(false);
  await retry;

  store.select("src/main.ts");
  const collapsed = store.open("src/main.ts");
  store.collapse("src");
  settle(true, "collapsed");
  await collapsed;
  expect(store.getSnapshot().notice).toBeUndefined();

  store.expand("src");
  await store.refresh();
  store.select("src/main.ts");
  const forgotten = store.open("src/main.ts");
  delete files.src;
  await store.refresh();
  settle(true, "forgotten");
  await forgotten;
  expect(store.getSnapshot().selected).toBeUndefined();
  expect(store.getSnapshot().notice).toBeUndefined();
});

test("a path that neither the page nor the host could copy says so", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { CLIPBOARD_WRITE } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { pageError } = await import("../src/pages/shared/pageClient");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  const writes: string[] = [];
  let hostFails: "refused" | "broken" | false = "refused";
  provider.call = (async (op: string, params: unknown) => {
    if (op !== CLIPBOARD_WRITE) return baseCall(op, params);
    writes.push((params as { text: string }).text);
    // The host's own refusal is a sentence for the person (RefusalStrings.personOnlyFromPage).
    if (hostFails === "refused")
      throw pageError("cmux.app.user_only", "Only you can start this, with a click or key in the page.");
    if (hostFails === "broken") throw pageError("test.clipboard_broken", "NSPasteboard error -25");
    return undefined;
  }) as typeof provider.call;
  const store = new FilesStore(provider, async () => {
    throw new Error("page clipboard refused");
  });
  await store.start();

  await store.copy("src/main.ts");
  expect(writes).toEqual(["src/main.ts"]);
  expect(store.getSnapshot().notice).toBe("Only you can start this, with a click or key in the page.");

  // Any other failure says so in a plain sentence; its raw text stays out of the page.
  store.select("src/store.ts");
  hostFails = "broken";
  await store.copy("src/store.ts");
  expect(store.getSnapshot().notice).toBe("Something went wrong. Try again.");

  // Another selection clears the notice, and a copy the host takes leaves none.
  store.select("src/main.ts");
  expect(store.getSnapshot().notice).toBeUndefined();
  hostFails = false;
  await store.copy("src/store.ts");
  expect(store.getSnapshot().notice).toBeUndefined();
});

test("a copy failure that arrives after the selection moved or a newer copy began is not shown", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { CLIPBOARD_WRITE } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { pageError } = await import("../src/pages/shared/pageClient");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  const writes: { resolve(): void; reject(error: Error): void }[] = [];
  provider.call = (async (op: string, params: unknown) => {
    if (op !== CLIPBOARD_WRITE) return baseCall(op, params);
    return new Promise<undefined>((resolve, reject) => writes.push({ resolve: () => resolve(undefined), reject }));
  }) as typeof provider.call;
  const store = new FilesStore(provider, async () => {
    throw new Error("page clipboard refused");
  });
  await store.start();
  const tick = () => new Promise<void>((resolve) => setTimeout(resolve, 0));
  const denied = () => pageError("test.clipboard_denied", "Clipboard access was denied");

  const moved = store.copy("src/main.ts");
  await tick();
  store.select("src/store.ts");
  writes[0]!.reject(denied());
  await moved;
  expect(store.getSnapshot().notice).toBeUndefined();

  const older = store.copy("src/main.ts");
  await tick();
  const newer = store.copy("src/store.ts");
  await tick();
  writes[2]!.resolve();
  writes[1]!.reject(denied());
  await Promise.all([older, newer]);
  expect(store.getSnapshot().notice).toBeUndefined();
});

test("creates folders, opens initialFile on start, and applies git status badges", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const files = structuredClone(sampleTree);
  const provider = new MockFilesProvider(files, {
    folder: "/Users/you/code/app",
    name: "app",
    initialFile: "docs/setup.md",
  });
  provider.gitStatuses = {
    "README.md": "M",
    "src/main.ts": "A",
    docs: "U",
  };
  const store = new FilesStore(provider);

  await store.start();
  await new Promise((resolve) => setTimeout(resolve, 0));

  expect(store.getSnapshot().activeFile?.path).toBe("docs/setup.md");
  expect(store.getSnapshot().rows.find((row) => row.path === "README.md")?.git).toBe("M");
  expect(store.getSnapshot().rows.find((row) => row.path === "docs/setup.md")?.git).toBe("U");

  const created = await store.createFolder("src", "hooks");
  expect(created).toBe(true);
  expect(store.getSnapshot().selected).toBe("src/hooks");
  expect(store.getSnapshot().rows.some((row) => row.path === "src/hooks" && row.kind === "directory")).toBe(true);

  const duplicate = await store.createFolder("src", "hooks");
  expect(duplicate).toBe(false);
  expect(store.getSnapshot().notice).toBe("A folder with that name already exists.");
});

test("renders empty state when tab has no folder, opens chosen/recent folders, and triggers native drag", async () => {
  const { createRoot } = await import("react-dom/client");
  const { FilesPage } = await import("../src/pages/files/FilesPage");
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const table = (await import("../src/pages/files/generated/strings.json")).default;
  const provider = new MockFilesProvider(structuredClone(sampleTree), {
    folder: null,
    name: null,
    home: "/Users/you",
  });
  provider.recentFolders = [
    { path: "/Users/you/code/app", name: "app", openedAt: 2000 },
    { path: "/Users/you/code/web", name: "web", openedAt: 1000 },
  ];
  provider.pickedFolder = { folder: "/Users/you/code/picked", name: "picked" };
  const store = new FilesStore(provider);
  act(() => root?.unmount());
  root = createRoot(host);
  act(() => root!.render(<FilesPage store={store} strings={createStrings(table)} />));
  await act(() => store.start());
  await act(async () => void (await new Promise((resolve) => setTimeout(resolve, 0))));

  expect(host.querySelector(".fv-empty-title")?.textContent).toBe("Open a folder");
  expect(host.textContent).toContain("Recent Folders");
  expect(host.textContent).toContain("app");

  await act(() => store.openFolder("/Users/you/code/app"));
  expect(store.getSnapshot().root?.folder).toBe("/Users/you/code/app");
  expect(host.querySelector(".fv-sb-root")?.textContent).toBe("app");

  const { FilesOps } = await import("../src/pages/files/types");
  const baseCall = provider.call.bind(provider);
  let resolveDrag: (() => void) | undefined;
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.startDrag) {
      await baseCall(op, params);
      await new Promise<void>((resolve) => {
        resolveDrag = resolve;
      });
      return { awaited: true };
    }
    return baseCall(op, params);
  }) as typeof provider.call;

  act(() => store.startDrag("src"));
  expect(store.getSnapshot().draggingPath).toBe("src");
  expect(host.querySelector(".fv-root")?.getAttribute("data-dragging")).toBe("true");
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
    resolveDrag?.();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(store.getSnapshot().draggingPath).toBeUndefined();
  expect(host.querySelector(".fv-root")?.getAttribute("data-dragging")).toBeNull();

  act(() => store.startDragFolder("/Users/you/code/web"));
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
    resolveDrag?.();
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(provider.dragged).toEqual(["src", "/Users/you/code/web"]);

  await act(() => store.chooseFolder());
  expect(store.getSnapshot().root?.folder).toBe("/Users/you/code/picked");
});

test("ranks visible search matches above dotfolders and navigates Back/Forward across opened folders", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider } = await import("../src/pages/files/mockProvider");
  const provider = new MockFilesProvider(
    {
      ".acpmux": { "acpmux.bg-8f213de250e8.lock": null },
      ".capy": { device: {} },
      Desktop: {},
      Developer: { "design-lab": {} },
    },
    { folder: "/Users/lucas", name: "lucas", home: "/Users/lucas" },
  );
  const store = new FilesStore(provider);
  await store.start();
  store.prefetchForSearch();
  await new Promise((resolve) => setTimeout(resolve, 0));

  const hits = store.searchEntries("de").map((h) => h.path);
  expect(hits.slice(0, 3)).toEqual(["Desktop", "Developer", "Developer/design-lab"]);
  expect(hits).not.toContain(".acpmux/acpmux.bg-8f213de250e8.lock");

  await store.openFolder("/Users/lucas/Developer");
  expect(store.getSnapshot().root?.folder).toBe("/Users/lucas/Developer");
  expect(store.getSnapshot().canGoBack).toBe(true);

  store.goBack();
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().root?.folder).toBe("/Users/lucas");
  expect(store.getSnapshot().canGoForward).toBe(true);

  store.goForward();
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().root?.folder).toBe("/Users/lucas/Developer");
});

test("switching files while saveActive is in flight preserves post-save edits and clears saved drafts cleanly", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { FilesOps } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  let releaseSave: (() => void) | undefined;
  let holdSave = false;
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.save && holdSave) {
      await new Promise<void>((resolve) => {
        releaseSave = resolve;
      });
    }
    return baseCall(op, params);
  }) as typeof provider.call;

  const store = new FilesStore(provider);
  await store.start();

  // Case 1: Save v2, edit further to v3 while save is in flight, switch to package.json, then save resolves.
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  store.setDraft("# v2");
  holdSave = true;
  const save1 = store.saveActive();
  store.setDraft("# v3");
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.path).toBe("package.json");

  releaseSave?.();
  await save1;

  // Reopening README.md must restore the post-save "# v3" draft instead of dropping it on hash mismatch.
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.text).toBe("# v3");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);

  // Case 2: Save v3 with no further edits, switch to package.json, save resolves -> reopening is clean.
  const save2 = store.saveActive();
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));
  releaseSave?.();
  await save2;

  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.text).toBe("# v3");
  expect(store.getSnapshot().activeFile?.dirty).toBe(false);

  // Case 3: Save v4, switch away and back before save resolves -> activeFile adopts the new hash and clears dirty.
  store.setDraft("# v4");
  const save3 = store.saveActive();
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);
  releaseSave?.();
  await save3;
  expect(store.getSnapshot().activeFile?.path).toBe("README.md");
  expect(store.getSnapshot().activeFile?.dirty).toBe(false);
});

test("reopening a file while its save is in flight does not lose post-save edits when the read returns the old hash after save finishes", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { FilesOps } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  let holdSave = false;
  let releaseSave: (() => void) | undefined;
  let holdReadmeRead = false;
  let releaseReadmeRead: (() => void) | undefined;
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.save && holdSave) {
      await new Promise<void>((resolve) => {
        releaseSave = resolve;
      });
      return baseCall(op, params);
    }
    if (op === FilesOps.read && holdReadmeRead && (params as { path?: string }).path === "README.md") {
      // Capture pre-save disk contents before the save commits, then deliver the read after save finishes.
      const preSaveRead = await baseCall(op, params);
      await new Promise<void>((resolve) => {
        releaseReadmeRead = resolve;
      });
      return preSaveRead;
    }
    return baseCall(op, params);
  }) as typeof provider.call;

  const store = new FilesStore(provider);
  await store.start();
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));

  // Save v2, type v3, switch to package.json, then reopen README.md while save is still in flight.
  store.setDraft("# v2");
  holdSave = true;
  const savePromise = store.saveActive();
  store.setDraft("# v3");
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));

  holdReadmeRead = true;
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.loading).toBe(true);

  // Save finishes first (rebasing draft to v2's new hash), then the stale pre-save read returns.
  releaseSave?.();
  await savePromise;
  releaseReadmeRead?.();
  await new Promise((resolve) => setTimeout(resolve, 0));

  expect(store.getSnapshot().activeFile?.path).toBe("README.md");
  expect(store.getSnapshot().activeFile?.text).toBe("# v3");
  expect(store.getSnapshot().activeFile?.savedText).toBe("# v2");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);

  // Navigating away and back must keep the "# v3" draft intact.
  holdReadmeRead = false;
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  expect(store.getSnapshot().activeFile?.text).toBe("# v3");
  expect(store.getSnapshot().activeFile?.dirty).toBe(true);
});

test("FilesPage closes quick open across Home navigation and resets search and inline creation on root folder switch", async () => {
  const { createRoot } = await import("react-dom/client");
  const { FilesPage } = await import("../src/pages/files/FilesPage");
  const { FilesStore } = await import("../src/pages/files/store");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const { createStrings } = await import("../src/pages/shared/i18n");
  const table = (await import("../src/pages/files/generated/strings.json")).default;

  const provider = new MockFilesProvider(structuredClone(sampleTree), {
    folder: "/Users/you/code/app",
    name: "app",
  });
  const store = new FilesStore(provider);
  await store.start();
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));

  act(() => root?.unmount());
  root = createRoot(host);
  act(() => root!.render(<FilesPage store={store} strings={createStrings(table)} />));

  // Open Quick Open with Cmd+P and type a query.
  act(() => {
    window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "p", metaKey: true, bubbles: true }));
  });
  const quickInput = host.querySelector<HTMLInputElement>(".fv-quick-input");
  expect(quickInput).not.toBeNull();

  // Navigating Home and reopening a file must not pop Quick Open back open.
  act(() => store.goHome());
  expect(host.querySelector(".fv-quick-pop")).toBeNull();
  await act(async () => {
    store.openFile("package.json");
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  expect(host.querySelector(".fv-quick-pop")).toBeNull();

  // Typing a search query in Quick Open in folder A must reset when switching to folder B.
  act(() => {
    window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "p", metaKey: true, bubbles: true }));
  });
  const searchInput = host.querySelector<HTMLInputElement>(".fv-quick-input")!;
  act(() => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(searchInput, "pkg");
    searchInput.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
  expect(host.querySelector<HTMLInputElement>(".fv-quick-input")?.value).toBe("pkg");

  await act(() => store.openFolder("/Users/you/code/other"));
  expect(host.querySelector(".fv-quick-pop")).toBeNull();
  expect(host.querySelector<HTMLInputElement>(".fv-home-search input")?.value ?? "").toBe("");

  // Starting an inline file creator in the sidebar must also reset when switching root folders.
  const newFileBtn = host.querySelector<HTMLButtonElement>('[aria-label="New file"]');
  expect(newFileBtn).not.toBeNull();
  act(() => newFileBtn!.click());
  expect(host.querySelector(".fv-tree-input")).not.toBeNull();

  await act(() => store.openFolder("/Users/you/code/app"));
  expect(host.querySelector(".fv-tree-input")).toBeNull();
});

test("when a reopened file reads the new saved hash before the save reply lands, restoring post-save edits bumps loadSeq so the editor reloads", async () => {
  const { FilesStore } = await import("../src/pages/files/store");
  const { FilesOps } = await import("../src/pages/files/types");
  const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
  const provider = new MockFilesProvider(structuredClone(sampleTree));
  const baseCall = provider.call.bind(provider);
  let holdSaveReply = false;
  let releaseSaveReply: (() => void) | undefined;
  provider.call = (async (op: string, params: unknown) => {
    if (op === FilesOps.save && holdSaveReply) {
      // Disk write completes first, while the RPC reply back to the page is delayed.
      const saved = await baseCall(op, params);
      await new Promise<void>((resolve) => {
        releaseSaveReply = resolve;
      });
      return saved;
    }
    return baseCall(op, params);
  }) as typeof provider.call;

  const store = new FilesStore(provider);
  await store.start();
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));

  store.setDraft("# v2");
  holdSaveReply = true;
  const savePromise = store.saveActive();
  store.setDraft("# v3");
  store.openFile("package.json");
  await new Promise((resolve) => setTimeout(resolve, 0));

  // Reopen README.md after the disk write committed "# v2" but before the save reply returned.
  store.openFile("README.md");
  await new Promise((resolve) => setTimeout(resolve, 0));
  const beforeReply = store.getSnapshot().activeFile!;
  expect(beforeReply.text).toBe("# v2");
  expect(beforeReply.dirty).toBe(false);

  // When the save reply arrives, it restores "# v3" AND increments loadSeq so mounted editors reload it,
  // while keeping navSeq unchanged so Quick Open and later saves are unaffected.
  releaseSaveReply?.();
  await savePromise;
  const afterReply = store.getSnapshot().activeFile!;
  expect(afterReply.text).toBe("# v3");
  expect(afterReply.dirty).toBe(true);
  expect(afterReply.loadSeq).toBeGreaterThan(beforeReply.loadSeq);
  expect(afterReply.navSeq).toBe(beforeReply.navSeq);

  // Saving the recovered draft immediately afterwards succeeds cleanly and clears saving/dirty.
  holdSaveReply = false;
  await store.saveActive();
  expect(store.getSnapshot().activeFile?.saving).toBe(false);
  expect(store.getSnapshot().activeFile?.dirty).toBe(false);
});

function openUntilLoaded(store: import("../src/pages/files/store").FilesStore, path: string): Promise<void> {
  return new Promise((resolve) => {
    const stop = store.subscribe(() => {
      const file = store.getSnapshot().activeFile;
      if (file?.path !== path || file.loading) return;
      stop();
      resolve();
    });
    store.openFile(path);
  });
}

for (const scenario of ["undo", "second switch", "newer edit", "undo on reopen", "refusal"] as const) {
  test(`Files keeps the latest draft across a delayed save reply: ${scenario}`, async () => {
    const { FilesStore } = await import("../src/pages/files/store");
    const { FilesOps } = await import("../src/pages/files/types");
    const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
    const provider = new MockFilesProvider(structuredClone(sampleTree));
    const call = provider.call.bind(provider);
    const writes: unknown[] = [];
    let release!: () => void;
    const reply = new Promise<void>((resolve) => {
      release = resolve;
    });
    provider.call = (async (op: string, params: unknown) => {
      if (op !== FilesOps.save) return call(op, params);
      writes.push(params);
      if (scenario === "refusal" && writes.length === 1) {
        await reply;
        throw new Error("Write refused");
      }
      const saved = await call(op, params);
      await reply;
      return saved;
    }) as typeof provider.call;

    const store = new FilesStore(provider);
    await store.start();
    const active = () => store.getSnapshot().activeFile!;
    const open = (path: string) => openUntilLoaded(store, path);
    const path = "README.md";
    await open(path);
    const original = active().text;
    store.setDraft("# Requested");
    const saving = store.saveActive();
    const draft = scenario === "undo" ? original : "# Later edit";
    store.setDraft(draft);
    await open("package.json");
    if (scenario !== "undo" && scenario !== "refusal") {
      // The write has landed. Its reply has not yet rebased the hidden draft.
      await open(path);
      expect(active().text).toBe("# Requested");
      expect(active().saving).toBe(false);
      if (scenario !== "second switch") store.setDraft("# Most recent");
      if (scenario === "undo on reopen") store.setDraft("# Requested");
      await open("package.json");
    }
    release();
    await saving;
    expect(active().path).toBe("package.json");
    expect(writes).toHaveLength(1);

    await open(path);
    if (scenario === "undo on reopen") {
      expect(active().text).toBe("# Requested");
      expect(active().dirty).toBe(false);
      return;
    }
    const text = scenario === "newer edit" ? "# Most recent" : draft;
    expect(active().text).toBe(text);
    expect(active().dirty).toBe(true);
    expect(active().savedText).toBe(scenario === "refusal" ? original : "# Requested");
    const baseHash = active().hash;
    await store.saveActive();
    expect(writes).toHaveLength(2);
    expect(writes[1]).toEqual({ path, text, baseHash });
    expect(active().dirty).toBe(false);
    expect(await call(FilesOps.read, { path })).toMatchObject({ text });
  });
}

for (const outcome of ["saved", "later edit", "refused"] as const) {
  test(`reopening the same disk version keeps one Files save in flight: ${outcome}`, async () => {
    const { FilesStore } = await import("../src/pages/files/store");
    const { FilesOps } = await import("../src/pages/files/types");
    const { MockFilesProvider, sampleTree } = await import("../src/pages/files/mockProvider");
    const provider = new MockFilesProvider(structuredClone(sampleTree));
    const call = provider.call.bind(provider);
    const writes: unknown[] = [];
    let release!: () => void;
    const beforeWrite = new Promise<void>((resolve) => {
      release = resolve;
    });
    provider.call = (async (op: string, params: unknown) => {
      if (op === FilesOps.save) {
        writes.push(params);
        if (writes.length === 1) {
          await beforeWrite;
          if (outcome === "refused") throw new Error("Write refused");
        }
      }
      return call(op, params);
    }) as typeof provider.call;

    const store = new FilesStore(provider);
    await store.start();
    const active = () => store.getSnapshot().activeFile!;
    const path = "README.md";
    await openUntilLoaded(store, path);
    const oldHash = active().hash;
    store.setDraft("# Requested");
    const saving = store.saveActive();
    await openUntilLoaded(store, "package.json");
    expect(active().saving).toBe(false);
    await openUntilLoaded(store, path);
    const repeated = store.saveActive();
    expect(writes).toHaveLength(1);
    expect(active().saving).toBe(true);
    if (outcome === "later edit") store.setDraft("# Later edit");
    release();
    await Promise.all([saving, repeated]);

    expect(active().saving).toBe(false);
    expect(active().dirty).toBe(outcome !== "saved");
    expect(Boolean(store.getSnapshot().notice)).toBe(outcome === "refused");
    expect(active().hash === oldHash).toBe(outcome === "refused");
    expect(writes).toHaveLength(1);
    if (outcome === "saved") return;
    const text = outcome === "later edit" ? "# Later edit" : "# Requested";
    const baseHash = active().hash;
    await store.saveActive();
    expect(writes[1]).toEqual({ path, text, baseHash });
    expect(active().dirty).toBe(false);
    expect(store.getSnapshot().notice).toBeUndefined();
    expect(await call(FilesOps.read, { path })).toMatchObject({ text });
  });
}
