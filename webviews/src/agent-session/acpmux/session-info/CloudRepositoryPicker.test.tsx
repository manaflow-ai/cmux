import { afterEach, expect, test } from "bun:test";
import { act, createRef, type ComponentProps } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { CloudRepositoryPicker } from "./CloudRepositoryPicker";

type AttachedCloudRepo = Parameters<ComponentProps<typeof CloudRepositoryPicker>["onAttached"]>[0];

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const pendingRafs = new Set<ReturnType<typeof setTimeout>>();

class StubResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "SVGElement",
    "Element",
    "Document",
    "ShadowRoot",
    "MouseEvent",
    "KeyboardEvent",
    "getComputedStyle",
    "ResizeObserver",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);
  const raf = (fn: FrameRequestCallback) => {
    const id = setTimeout(() => {
      pendingRafs.delete(id);
      fn(Date.now());
    }, 0);
    pendingRafs.add(id);
    return id as unknown as number;
  };
  const caf = (id: number) => {
    const handle = id as unknown as ReturnType<typeof setTimeout>;
    pendingRafs.delete(handle);
    clearTimeout(handle);
  };
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Element: win.Element,
    Document: win.Document,
    ShadowRoot: win.ShadowRoot,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    ResizeObserver: StubResizeObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  for (const id of pendingRafs) clearTimeout(id);
  pendingRafs.clear();
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  for (const id of pendingRafs) clearTimeout(id);
  pendingRafs.clear();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const REPOS = [{ fullName: "manaflow-ai/cmux", source: "installation" as const }];

async function flushTimers() {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0));
  });
  await act(async () => {});
}

test("search input ignores IME keyCode 229 and modified Enter/Escape chords, while plain Escape closes", async () => {
  const container = installDom();
  const anchor = createRef<HTMLElement>();
  const attached: AttachedCloudRepo[] = [];
  const openChanges: boolean[] = [];
  const addCalls: string[] = [];

  const request = async <T = unknown,>(method: string, params?: Record<string, unknown>): Promise<T> => {
    if (method === "cloud.repo.list") return { repos: REPOS } as T;
    if (method === "cloud.repo.add") {
      addCalls.push(String(params?.repo));
      return { state: "done", repo: String(params?.repo), folder: "/repo", head: "main" } as T;
    }
    return {} as T;
  };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <CloudRepositoryPicker
        session="sess-ime"
        anchor={anchor}
        point={{ left: 10, top: 10, right: 50, bottom: 34 }}
        open={true}
        onOpenChange={(next) => openChanges.push(next)}
        onAttached={(repo) => attached.push(repo)}
        request={request}
      />,
    );
  });
  await flushTimers();

  const input = dom!.window.document.querySelector<HTMLInputElement>(".acpmux-cloud-repository-search")!;
  expect(input).not.toBeNull();

  // IME keyCode 229 Enter and Escape must not attach or close.
  for (const key of ["Enter", "Escape"]) {
    const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    Object.defineProperty(event, "keyCode", { value: 229 });
    await act(async () => void input.dispatchEvent(event));
  }
  expect(addCalls).toEqual([]);
  expect(openChanges).toEqual([]);

  // Modified Enter and Escape chords must not attach or close.
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    for (const key of ["Enter", "Escape"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  expect(addCalls).toEqual([]);
  expect(openChanges).toEqual([]);

  // Plain Escape closes and prevents default.
  const plainEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => void input.dispatchEvent(plainEsc));
  expect(plainEsc.defaultPrevented).toBe(true);
  expect(openChanges).toEqual([false]);
});

test("attach deduplicates same-tick Enter submits and ignores late attach responses after popover closes", async () => {
  const container = installDom();
  const anchor = createRef<HTMLElement>();
  const attached: AttachedCloudRepo[] = [];
  const openChanges: boolean[] = [];
  const addCalls: string[] = [];
  let resolveAdd!: (reply: unknown) => void;

  const request = <T = unknown,>(method: string, params?: Record<string, unknown>): Promise<T> => {
    if (method === "cloud.repo.list") return Promise.resolve({ repos: REPOS } as T);
    if (method === "cloud.repo.add") {
      addCalls.push(String(params?.repo));
      return new Promise<T>((resolve) => {
        resolveAdd = resolve as (reply: unknown) => void;
      });
    }
    return Promise.resolve({} as T);
  };

  const draw = (open: boolean) =>
    act(async () => {
      root!.render(
        <CloudRepositoryPicker
          session="sess-race"
          anchor={anchor}
          point={{ left: 10, top: 10, right: 50, bottom: 34 }}
          open={open}
          onOpenChange={(next) => openChanges.push(next)}
          onAttached={(repo) => attached.push(repo)}
          request={request}
        />,
      );
    });

  root = createRoot(container);
  await draw(true);
  await flushTimers();

  const input = dom!.window.document.querySelector<HTMLInputElement>(".acpmux-cloud-repository-search")!;
  expect(input).not.toBeNull();
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(addCalls).toEqual(["manaflow-ai/cmux"]);

  // Close the popover before cloud.repo.add resolves.
  await draw(false);
  await act(async () => {
    resolveAdd({ state: "done", repo: "manaflow-ai/cmux", folder: "/repo", head: "main" });
    await Promise.resolve();
  });
  expect(attached).toEqual([]);
  expect(openChanges).toEqual([]);
});

test("Enter ignores stale results during the query debounce gap and attaches once the new query's results arrive", async () => {
  const container = installDom();
  const anchor = createRef<HTMLElement>();
  const addCalls: string[] = [];
  let resolveFiltered!: (reply: unknown) => void;

  const request = <T = unknown,>(method: string, params?: Record<string, unknown>): Promise<T> => {
    if (method === "cloud.repo.list") {
      if (params?.query === "beta") {
        return new Promise<T>((resolve) => {
          resolveFiltered = resolve as (reply: unknown) => void;
        });
      }
      return Promise.resolve({ repos: [{ fullName: "acme/alpha", source: "installation" }] } as T);
    }
    if (method === "cloud.repo.add") {
      addCalls.push(String(params?.repo));
      return Promise.resolve({ state: "done", repo: String(params?.repo), folder: "/repo", head: "main" } as T);
    }
    return Promise.resolve({} as T);
  };

  await act(async () => {
    root = createRoot(container);
    root.render(
      <CloudRepositoryPicker
        session="sess-debounce"
        anchor={anchor}
        point={{ left: 10, top: 10, right: 50, bottom: 34 }}
        open={true}
        onOpenChange={() => undefined}
        onAttached={() => undefined}
        request={request}
      />,
    );
  });
  await flushTimers();

  const input = dom!.window.document.querySelector<HTMLInputElement>(".acpmux-cloud-repository-search")!;
  expect(input).not.toBeNull();

  // Type a new query: during the 120 ms debounce gap, loading is still false and old repos are still shown.
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "beta");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // Pressing Enter during the debounce gap must NOT attach the stale "acme/alpha" result.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(addCalls).toEqual([]);

  // Wait for the debounced search to fire, then resolve it with "acme/beta".
  const startedAt = Date.now();
  while (!resolveFiltered && Date.now() - startedAt < 2000) {
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
  expect(resolveFiltered).toBeDefined();

  await act(async () => {
    resolveFiltered({ repos: [{ fullName: "acme/beta", source: "installation" }] });
    await Promise.resolve();
  });
  await act(async () => {});

  // Now Enter attaches the matching "acme/beta" result.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(addCalls).toEqual(["acme/beta"]);
});
