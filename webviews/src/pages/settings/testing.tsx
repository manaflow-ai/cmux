// Test helpers: the page rendered on the mock provider (over the pane-protocol mock transport
// pair) with memory history. Import it after installDom() (./testDom). Not shipped.
import { createMemoryHistory, type AnyRouter } from "@tanstack/react-router";
import { act, type ReactNode } from "react";
import { fileURLToPath } from "node:url";
import type { Root } from "react-dom/client";
import { SettingsPage } from "./components/SettingsPage";
import { CARD_IDS, loadCards } from "./components/cardModules";
import { SettingsContext } from "./context";
import { createMockClient, type MockOptions, type MockSettingsProvider } from "./mockProvider";
import { preparedSearchOptions } from "./preparedSearch";
import { SettingsStore, type ModelsRetry } from "./store";
import { setLocale } from "./strings";

// A page drawn here rehearses no search after its text is ready (SearchRehearsal): a test that is
// not about it would see its rows come and go. searchRehearsal.test turns it on.
preparedSearchOptions.rehearse = false;

// React DOM decides once, when its module first evaluates, whether it runs in a DOM (native
// `input` events drive onChange). bun runs all test files in one process with one module
// cache, and other files import react-dom before they install a DOM, which leaves onChange dead
// for text fields in every later file. This helper is imported after installDom(), so it
// evaluates its own copy of the React DOM client build (dropped from the require cache first),
// which sees the DOM as a browser would. Files that already hold the old copy keep it.
const clientBuild = process.env.NODE_ENV === "production" ? "production" : "development";
const clientPath = fileURLToPath(
  new URL(`./cjs/react-dom-client.${clientBuild}.js`, import.meta.resolve("react-dom/client")),
);
delete require.cache[clientPath];
const { createRoot } = require(clientPath) as typeof import("react-dom/client");

export type Rendered = {
  provider: MockSettingsProvider;
  store: SettingsStore;
  container: HTMLElement;
  history: ReturnType<typeof createMemoryHistory>;
  unmount(): void;
};

export async function settle(): Promise<void> {
  await act(async () => {
    // The mock transport delivers each message in its own microtask; a macrotask boundary
    // drains every chained call, reply and event.
    for (let index = 0; index < 3; index += 1) await new Promise((resolve) => setTimeout(resolve, 0));
  });
}

export async function renderPage(
  options: {
    mock?: MockOptions;
    path?: string;
    locale?: string;
    setup?: (provider: MockSettingsProvider) => void;
    /** Leave every card's More Options closed (the default opens them, so a test reaches every row). */
    closedMore?: boolean;
    /** Draw the page while the store still starts, as the app does: a read the mock holds stays pending. */
    drawBeforeStart?: boolean;
    /** Wraps the page (a React Profiler that counts its commits). */
    wrap?: (page: ReactNode) => ReactNode;
    /** The store's Models re-reads (default: the app's). */
    modelsRetry?: ModelsRetry;
  } = {},
): Promise<Rendered> {
  setLocale(options.locale ?? "en");
  // Every card's chunk, once per process: the app loads a section's cards before it draws (its route
  // loader and paint gate), and a test reads the page a few macrotasks after a navigation.
  await loadCards(CARD_IDS);
  const mock = createMockClient(options.mock);
  options.setup?.(mock.provider);
  const store = new SettingsStore(mock.client, options.modelsRetry ? { modelsRetry: options.modelsRetry } : {});
  const started = store.start();
  if (options.drawBeforeStart) void started.catch(() => undefined);
  else await act(async () => await started);
  const history = createMemoryHistory({ initialEntries: [options.path ?? "/settings/general"] });
  const container = document.createElement("div");
  container.id = "root";
  document.body.append(container);
  let root: Root | null = null;
  await act(async () => {
    root = createRoot(container);
    const settings = <SettingsPage store={store} history={history} />;
    root.render(options.wrap ? options.wrap(settings) : settings);
  });
  await settle();
  if (!options.closedMore) await openMoreOptions(container);
  return {
    provider: mock.provider,
    store,
    container,
    history,
    unmount() {
      act(() => root?.unmount());
      container.remove();
      store.dispose();
      mock.close();
    },
  };
}

/** One card alone on the mock provider's started store, outside the page layout (a card the
 * checked-in schema export does not place yet). `history` is unused: the card has no router. */
export async function renderCard(
  card: ReactNode,
  options: { mock?: MockOptions; setup?: (provider: MockSettingsProvider) => void } = {},
): Promise<Rendered> {
  setLocale("en");
  const mock = createMockClient(options.mock);
  options.setup?.(mock.provider);
  const store = new SettingsStore(mock.client);
  await act(async () => await store.start());
  const history = createMemoryHistory({ initialEntries: ["/settings/agents"] });
  const container = document.createElement("div");
  document.body.append(container);
  let root: Root | null = null;
  await act(async () => {
    root = createRoot(container);
    root.render(
      <SettingsContext.Provider value={{ store, router: null as unknown as AnyRouter }}>
        {card}
      </SettingsContext.Provider>,
    );
  });
  await settle();
  return {
    provider: mock.provider,
    store,
    container,
    history,
    unmount() {
      act(() => root?.unmount());
      container.remove();
      store.dispose();
      mock.close();
    },
  };
}

/** Opens every closed More Options on the page (a page a test renders, or one it navigated to). */
export async function openMoreOptions(container: ParentNode): Promise<void> {
  const closed = [...container.querySelectorAll<HTMLElement>('.more-options[aria-expanded="false"]')];
  if (closed.length === 0) return;
  await act(async () => closed.forEach((toggle) => toggle.click()));
  await settle();
}

export function rowElement(container: ParentNode, key: string): HTMLElement {
  const row = container.querySelector<HTMLElement>(`[data-row-key="${key}"]`);
  if (!row) throw new Error(`row ${key} is not rendered`);
  return row;
}

/** The texts the search marks inside `element` (components/Highlight.tsx), in document order. */
export function markedTexts(element: Element): string[] {
  return [...element.querySelectorAll("mark")].map((mark) => mark.textContent ?? "");
}

/** Sets a form control's value the way typing does, so React sees the change. */
export async function changeValue(
  element: HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement,
  value: string,
): Promise<void> {
  await act(async () => {
    const proto = Object.getPrototypeOf(element) as object;
    Object.getOwnPropertyDescriptor(proto, "value")!.set!.call(element, value);
    element.dispatchEvent(new window.Event(element.tagName === "SELECT" ? "change" : "input", { bubbles: true }));
  });
  await settle();
}

export async function fire(element: Element, type: string, init: KeyboardEventInit = {}): Promise<void> {
  await act(async () => {
    // A mouse event carries its button (0, the primary one), as a real press does: Listbox opens a
    // row only on a primary press.
    const event = type.startsWith("key")
      ? new window.KeyboardEvent(type, { bubbles: true, cancelable: true, ...init })
      : type.startsWith("mouse")
        ? new window.MouseEvent(type, { bubbles: true, cancelable: true, ...init })
        : new window.Event(type, { bubbles: true, cancelable: true });
    element.dispatchEvent(event);
  });
  await settle();
}

export async function click(element: Element): Promise<void> {
  await act(async () => {
    (element as HTMLElement).click();
  });
  await settle();
}

/** Resets a row the way a person does now that rows have no Reset button: right-click its title,
 * then Reset to Default (Use Theme Color on a color row). */
export async function resetRow(container: ParentNode, key: string): Promise<void> {
  const title = rowElement(container, key).querySelector(".row-title");
  if (!title) throw new Error(`row ${key} has no title`);
  await act(async () => {
    title.dispatchEvent(
      new window.MouseEvent("contextmenu", { bubbles: true, cancelable: true, clientX: 40, clientY: 60 }),
    );
  });
  const items = [...document.querySelectorAll<HTMLButtonElement>("[role=menu] [role=menuitem]")];
  const item = items.find(
    (button) => button.textContent === "Reset to Default" || button.textContent === "Use Theme Color",
  );
  if (!item) throw new Error(`row ${key} has no reset item`);
  await click(item);
}

/** The params of every `op` call the provider received, without the idempotency key. */
export function ops(provider: MockSettingsProvider, op: string): unknown[] {
  return provider.log
    .filter((entry) => entry.op === op)
    .map((entry) => {
      const { idempotency_key: _key, ...rest } = entry.params as Record<string, unknown>;
      return rest;
    });
}

/** Runs `work` inside act and lets the store's follow-up refresh settle. */
export async function run<T>(work: () => T | Promise<T>): Promise<T> {
  let result: T | undefined;
  await act(async () => {
    result = await work();
  });
  await settle();
  return result as T;
}

/** The GitHub card's Add GitHub Account… menu, then its `way` (`cli`: GitHub CLI, `app`: the cmux GitHub App). */
export async function addGitHubAccount(container: ParentNode, way: "cli" | "app"): Promise<void> {
  const card = container.querySelector('[data-card="github-connection"]');
  const button = card?.querySelector('[data-menu="github-add"]');
  if (!button) throw new Error("the GitHub card has no Add GitHub Account… menu");
  await click(button);
  const item = document.querySelector(`[role="menuitem"][data-value="${way}"]`);
  if (!item) throw new Error(`Add GitHub Account… has no ${way} item`);
  await click(item);
}

/** A GitHub identity row's More menu, then its `action` item (signOut, remove, reconfigure, disconnect, installApp). */
export async function githubRowAction(row: Element, action: string): Promise<void> {
  const button = row.querySelector('[data-menu^="github-"]');
  if (!button) throw new Error("the GitHub row has no More menu");
  await click(button);
  const item = document.querySelector(`[role="menuitem"][data-value="${action}"]`);
  if (!item) throw new Error(`the GitHub row's menu has no ${action} item`);
  await click(item);
}
