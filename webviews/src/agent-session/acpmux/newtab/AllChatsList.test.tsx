import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { rememberChats, resetSettledChatsForTests, settledChats } from "./settledCache";
import { resetDeviceChatsForTests, setDeviceChats } from "./deviceChats";
import { useChatPages, type AllChatsPage, type LoadChatsPage } from "./allChatsListModel";
import { settleReact } from "../../../../test/support/domTeardown";

type Request = {
  params: Parameters<LoadChatsPage>[0];
  resolve(page: AllChatsPage | undefined): void;
  reject(error: unknown): void;
};

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "localStorage",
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
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  resetDeviceChatsForTests();
  resetSettledChatsForTests();
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  resetDeviceChatsForTests();
  resetSettledChatsForTests();
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

function Probe({ load, shareSettled = true }: { load: LoadChatsPage; shareSettled?: boolean }) {
  const { state, fetchPage } = useChatPages(load, shareSettled);
  return (
    <div>
      <output
        data-loaded={state.loaded}
        data-loading={state.loading}
        data-cursor={state.nextCursor ?? ""}
        data-failed={state.failedCursor ?? ""}
        data-keys={state.rows.map((row) => row.key).join(",")}
      />
      <button type="button" data-more onClick={() => state.nextCursor && fetchPage(state.query, state.nextCursor)}>
        Load more
      </button>
    </div>
  );
}

function queuedLoad(requests: Request[]): LoadChatsPage {
  return (params) =>
    new Promise<AllChatsPage | undefined>((resolve, reject) => {
      requests.push({ params, resolve, reject });
    });
}

async function render(load: LoadChatsPage, shareSettled = true) {
  await act(async () => root!.render(<Probe key={String(shareSettled)} load={load} shareSettled={shareSettled} />));
}

const page = (nextCursor?: string): AllChatsPage => ({
  chats: [{ key: "claude:one", harness: "claude", title: "One", updatedAt: 1 }],
  ...(nextCursor ? { nextCursor } : {}),
});

test("a private chat list never reads or overwrites the shared local first page", async () => {
  const local = { rows: page().chats, nextCursor: "local-next", ready: true };
  rememberChats(local, 0);
  const requests: Request[] = [];
  await render(queuedLoad(requests), false);
  expect(container.querySelector("output")?.dataset.keys).toBe("");
  expect(container.querySelector("output")?.dataset.cursor).toBe("");
  expect(requests).toHaveLength(1);

  await act(async () => requests[0]!.resolve({
    chats: [{ key: "codex:remote", harness: "codex", updatedAt: 2 }],
    ready: true,
  }));
  expect(container.querySelector("output")?.dataset.keys).toBe("codex:remote");
  expect(settledChats()).toEqual(local);

  // A push can trigger a private first-page refresh, but its result stays private.
  await act(async () => setDeviceChats([]));
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.resolve({ chats: [], ready: true }));
  expect(settledChats()).toEqual(local);

  await render(queuedLoad(requests));
  expect(container.querySelector("output")?.dataset.keys).toBe("claude:one");
  expect(container.querySelector("output")?.dataset.cursor).toBe("local-next");
});

test("a late local refresh cannot replace the shared cache after its list unmounts", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () => requests[0]!.resolve(page("local-next")));
  const local = settledChats();
  await act(async () => setDeviceChats([]));
  expect(requests).toHaveLength(2);

  await render(queuedLoad(requests), false);
  expect(container.querySelector("output")?.dataset.keys).toBe("");
  expect(requests).toHaveLength(3);
  await act(async () => requests[1]!.resolve({ chats: [], ready: true }));
  expect(settledChats()).toEqual(local);
  await act(async () => requests[2]!.resolve({ chats: [], ready: true }));
  expect(settledChats()).toEqual(local);
});

test("a failed later page keeps its cursor and can be retried while its loader stays visible", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  expect(requests).toHaveLength(1);
  await act(async () => requests[0]!.resolve(page("page-2")));
  expect(container.querySelector("output")?.dataset.cursor).toBe("page-2");

  await act(async () => container.querySelector<HTMLButtonElement>("[data-more]")!.click());
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.reject(new Error("daemon unavailable")));
  const failed = container.querySelector("output")!;
  expect(failed.dataset.cursor).toBe("page-2");
  expect(failed.dataset.failed).toBe("page-2");

  await act(async () => container.querySelector<HTMLButtonElement>("[data-more]")!.click());
  expect(requests).toHaveLength(3);
  expect(requests[2]!.params.cursor).toBe("page-2");
  await act(async () => requests[2]!.resolve({ chats: [], ready: true }));
  expect(container.querySelector("output")?.dataset.failed).toBe("");
});

const chat = (key: string) => ({ key, harness: "claude", title: key, updatedAt: 1 });

test("a live refresh removes deleted chats when acpmux reports its complete list", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () => requests[0]!.resolve({ chats: [chat("claude:removed"), chat("claude:kept")], ready: true }));
  expect(container.querySelector("output")?.dataset.keys).toBe("claude:removed,claude:kept");

  // The index changed in another window while All chats stayed open.
  await act(async () => setDeviceChats([chat("claude:kept")]));
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.resolve({ chats: [chat("claude:kept")], ready: true }));

  expect(container.querySelector("output")?.dataset.keys).toBe("claude:kept");
});

test("a complete empty refresh removes the last deleted chat", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () => requests[0]!.resolve({ chats: [chat("claude:removed")], ready: true }));
  await act(async () => setDeviceChats([]));
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.resolve({ chats: [], ready: true }));

  expect(container.querySelector("output")?.dataset.keys).toBe("");
  expect(container.querySelector("output")?.dataset.cursor).toBe("");
});

test("a live refresh keeps older rows when the new first page still has a cursor", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () =>
    requests[0]!.resolve({ chats: [chat("claude:older"), chat("claude:newer")], nextCursor: "next", ready: true }),
  );
  await act(async () => setDeviceChats([chat("claude:newer")]));
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.resolve({ chats: [chat("claude:newer")], nextCursor: "next", ready: true }));

  // The missing row may simply have moved onto a later page.
  expect(container.querySelector("output")?.dataset.keys).toBe("claude:newer,claude:older");
  expect(container.querySelector("output")?.dataset.cursor).toBe("next");
});

test("a complete live list gains a cursor when the index grows past one page", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  const first = Array.from({ length: 100 }, (_, i) => chat(`claude:${i}`));
  await act(async () => requests[0]!.resolve({ chats: first, ready: true }));
  expect(container.querySelector("output")?.dataset.cursor).toBe("");

  // The first page's rows are unchanged, but an older imported chat now follows them.
  await act(async () => setDeviceChats(first));
  expect(requests).toHaveLength(2);
  await act(async () => requests[1]!.resolve({ chats: first, nextCursor: "older", ready: true }));
  expect(container.querySelector("output")?.dataset.cursor).toBe("older");

  await act(async () => container.querySelector<HTMLButtonElement>("[data-more]")!.click());
  expect(requests).toHaveLength(3);
  expect(requests[2]!.params.cursor).toBe("older");
  await act(async () => requests[2]!.resolve({ chats: [chat("claude:imported")], ready: true }));
  expect(container.querySelector("output")?.dataset.keys?.split(",")).toContain("claude:imported");
  expect(container.querySelector("output")?.dataset.cursor).toBe("");
});

test("a live refresh preserves the cursor after a later page has been loaded", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () => requests[0]!.resolve({ chats: [chat("claude:new")], nextCursor: "second", ready: true }));
  await act(async () => container.querySelector<HTMLButtonElement>("[data-more]")!.click());
  await act(async () => requests[1]!.resolve({ chats: [chat("claude:older")], nextCursor: "third", ready: true }));
  await act(async () => setDeviceChats([chat("claude:newest")]));
  expect(requests).toHaveLength(3);
  await act(async () =>
    requests[2]!.resolve({ chats: [chat("claude:newest")], nextCursor: "new-second", ready: true }),
  );
  expect(container.querySelector("output")?.dataset.keys).toBe("claude:newest,claude:new,claude:older");
  expect(container.querySelector("output")?.dataset.cursor).toBe("third");
});

test("a complete live refresh supersedes an outstanding older-page request", async () => {
  const requests: Request[] = [];
  await render(queuedLoad(requests));
  await act(async () => requests[0]!.resolve({ chats: [chat("claude:kept")], nextCursor: "old", ready: true }));
  await act(async () => container.querySelector<HTMLButtonElement>("[data-more]")!.click());
  expect(requests[1]!.params.cursor).toBe("old");

  await act(async () => setDeviceChats([chat("claude:kept")]));
  expect(requests).toHaveLength(3);
  await act(async () => requests[2]!.resolve({ chats: [chat("claude:kept")], ready: true }));
  expect(container.querySelector("output")?.dataset.cursor).toBe("");
  expect(container.querySelector("output")?.dataset.loading).toBe("false");

  // The previous cursor's snapshot is obsolete: it must not resurrect archived rows.
  await act(async () =>
    requests[1]!.resolve({
      chats: [chat("claude:archived")],
      nextCursor: "obsolete",
      ready: true,
    }),
  );
  expect(container.querySelector("output")?.dataset.keys).toBe("claude:kept");
  expect(container.querySelector("output")?.dataset.cursor).toBe("");
});
