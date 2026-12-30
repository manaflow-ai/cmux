import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import type { PageClient } from "../shared/pageClient";
import table from "./generated/strings.json";
import { StashPage } from "./StashPage";
import { StashStore } from "./store";
import { StashOps } from "./types";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "ResizeObserver",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: StubResizeObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const RECORDS = [
  {
    id: "st-1",
    name: "Work tabs",
    created_at_ms: 1_700_000_000_000,
    members: [{ id: "m-1", kind: "tab", title: "Example", url: "https://example.com" }],
  },
];

function makeClient(
  handlers: {
    restore?: () => Promise<unknown>;
    del?: () => Promise<unknown>;
  } = {},
): PageClient {
  return {
    call: async <T = unknown,>(op: string): Promise<T> => {
      if (op === StashOps.list) return RECORDS as T;
      if (op === StashOps.restore && handlers.restore) return (await handlers.restore()) as T;
      if (op === StashOps.delete && handlers.del) return (await handlers.del()) as T;
      return {} as T;
    },
    subscribe: async () => () => undefined,
    handle: () => () => undefined,
  };
}

test("StashPage search Escape ignores IME keyCode 229 and modified chords, while plain Escape clears query and stops propagation", async () => {
  const container = installDom();
  const store = new StashStore(makeClient());
  const strings = createStrings(table, ["en"]);
  const parentEscapes: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <div
        role="presentation"
        onKeyDown={(event) => {
          if (event.key === "Escape") parentEscapes.push(event.key);
        }}
      >
        <StashPage store={store} strings={strings} />
      </div>,
    );
  });
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });

  await act(async () => store.setQuery("example"));
  const search = container.querySelector<HTMLInputElement>(".stash-search")!;
  expect(search.value).toBe("example");

  // IME keyCode 229 Escape must not clear the search query.
  const imeEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  Object.defineProperty(imeEsc, "keyCode", { value: 229 });
  await act(async () => void search.dispatchEvent(imeEsc));
  expect(imeEsc.defaultPrevented).toBe(false);
  expect(store.getSnapshot().query).toBe("example");

  // Modified Escape chords must not clear the search query.
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    const modEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true, ...mod });
    await act(async () => void search.dispatchEvent(modEsc));
    expect(modEsc.defaultPrevented).toBe(false);
    expect(store.getSnapshot().query).toBe("example");
  }

  // Plain Escape clears query, prevents default, and stops propagation.
  parentEscapes.length = 0;
  const plainEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => void search.dispatchEvent(plainEsc));
  expect(plainEsc.defaultPrevented).toBe(true);
  expect(store.getSnapshot().query).toBe("");
  expect(parentEscapes).toEqual([]);
});

test("StashStore.stop() clears busy and hidden optimistic state when a mutation is in flight", async () => {
  let resolveRestore!: () => void;
  let resolveDelete!: (value: { deleted: boolean }) => void;
  const store = new StashStore(
    makeClient({
      restore: () =>
        new Promise<void>((resolve) => {
          resolveRestore = resolve;
        }),
      del: () =>
        new Promise<{ deleted: boolean }>((resolve) => {
          resolveDelete = resolve;
        }),
    }),
  );
  const unsub = store.subscribe(() => undefined);
  await store.start();
  await new Promise((resolve) => setTimeout(resolve, 0));

  const group = store.getSnapshot().groups[0]!;
  const restorePromise = store.restore(group);
  const deletePromise = store.delete(group);
  expect(store.getSnapshot().busy).toBe(true);
  expect(store.getSnapshot().groups.length).toBe(0);

  // Unsubscribing calls stop(): busy and hidden optimistic removals must reset cleanly.
  unsub();
  expect(store.getSnapshot().busy).toBe(false);
  expect(store.getSnapshot().groups.length).toBe(1);

  resolveRestore();
  resolveDelete({ deleted: false });
  await Promise.all([restorePromise, deletePromise]);
  expect(store.getSnapshot().busy).toBe(false);
});
