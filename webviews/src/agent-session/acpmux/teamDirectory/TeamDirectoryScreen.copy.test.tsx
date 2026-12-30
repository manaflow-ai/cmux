import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { COPIED_MS } from "../conversation/copyButtonModel";
import { TeamDirectoryScreen, type DirectoryLoad } from "./TeamDirectoryScreen";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

type Scheduled = { id: number; fn: () => void; delay: number; cleared: boolean };

function installDom() {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "setTimeout",
    "clearTimeout",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);

  const timers: Scheduled[] = [];
  let nextId = 1;
  const fakeSetTimeout = ((fn: () => void, delay = 0) => {
    const entry: Scheduled = { id: nextId++, fn, delay, cleared: false };
    timers.push(entry);
    return entry.id;
  }) as unknown as typeof setTimeout;
  const fakeClearTimeout = ((id: number) => {
    const entry = timers.find((item) => item.id === id);
    if (entry) entry.cleared = true;
  }) as unknown as typeof clearTimeout;

  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return { container: dom.window.document.getElementById("root")!, timers };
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

const NAVIGATOR = {
  teams: [{ id: "core", name: "Core", current: true, unread: 0 }],
  spaces: [],
  hits: [],
};

function makeSessionInfo(id: string) {
  return {
    session: { kind: "session", source: "cmux", id },
    teamId: "core",
    teamName: "Core",
    spaceTitle: `Space ${id}`,
    spaceKind: "project",
    standing: "talk",
    grants: [],
    people: [],
    agents: [],
    threads: [],
    rfds: [],
    actions: [{ action: "copyLink", link: `cmux://session/${id}` }],
  };
}

const makeLoad = (): DirectoryLoad => async (method, params) => {
  if (method === "navigator") return NAVIGATOR;
  if (method === "session_info") return makeSessionInfo(String(params.sessionId));
  return { resolved: [], candidates: [] };
};

test("Copy link shows Copied and automatically resets after COPIED_MS, and clears on unmount", async () => {
  const { container, timers } = installDom();
  const copied: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <TeamDirectoryScreen
        load={makeLoad()}
        initialSessionId="sa-1"
        copy={async (text) => {
          copied.push(text);
          return true;
        }}
      />,
    );
  });
  await act(async () => {});

  const copyButton = () =>
    [...container.querySelectorAll<HTMLButtonElement>(".tdir-session button")].find(
      (b) => b.textContent === "Copy link" || b.textContent === "Copied",
    )!;
  expect(copyButton().textContent).toBe("Copy link");

  await act(async () => copyButton().click());
  await act(async () => {});
  expect(copied).toEqual(["cmux://session/sa-1"]);
  expect(copyButton().textContent).toBe("Copied");

  const resetTimer = timers.find((entry) => entry.delay === COPIED_MS && !entry.cleared);
  expect(resetTimer).toBeDefined();

  await act(async () => resetTimer!.fn());
  expect(copyButton().textContent).toBe("Copy link");

  // Copy again and unmount: pending reset timer must be cancelled.
  await act(async () => copyButton().click());
  await act(async () => {});
  const pendingTimer = timers.filter((entry) => entry.delay === COPIED_MS && !entry.cleared).at(-1);
  expect(pendingTimer).toBeDefined();

  await act(async () => root!.unmount());
  root = undefined;
  expect(pendingTimer!.cleared).toBe(true);
});

test("Copy link recovers cleanly from rejected copy promises and synchronous throws", async () => {
  const { container } = installDom();
  let attempt = 0;

  await act(async () => {
    root = createRoot(container);
    root.render(
      <TeamDirectoryScreen
        load={makeLoad()}
        initialSessionId="sa-2"
        copy={() => {
          attempt += 1;
          if (attempt === 1) throw new Error("sync copy error");
          return Promise.reject(new Error("async copy error"));
        }}
      />,
    );
  });
  await act(async () => {});

  const copyButton = () =>
    [...container.querySelectorAll<HTMLButtonElement>(".tdir-session button")].find(
      (b) => b.textContent === "Copy link" || b.textContent === "Copied",
    )!;

  await act(async () => copyButton().click());
  await act(async () => {});
  expect(copyButton().textContent).toBe("Copy link");

  await act(async () => copyButton().click());
  await act(async () => {});
  expect(copyButton().textContent).toBe("Copy link");
});
