// Chief Home first-screen stability:
// 1. ConversationList must not render `.lg-list-empty` ("No conversations yet") while `loading` is true,
//    otherwise `.lg-list-rows` shifts upward when the inbox arrives (CLS).
// 2. HomeChannelsStore.start() subscribes to page streams and home events in parallel rather than serially.
// 3. DaemonGate invokes onFirstScreen once a visible non-connecting gate state (form/blocked) is shown,
//    and keeps it pending while still connecting.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { createStrings } from "../shared/i18n";
import { pageError, type PageClient } from "../shared/pageClient";
import { PAGE_CONNECTION } from "../shared/pageStreams";
import { settleReact } from "../../../test/support/domTeardown";
import { ConversationList } from "./ConversationList";
import { DaemonGate } from "./DaemonGate";
import { HomeChannelsStore } from "./store";
import { HomeOps } from "./types";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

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
    "sessionStorage",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    if (!saved.has(key)) saved.set(key, scope[key]);
  }
  class FakeResizeObserver {
    observe() {}
    unobserve() {}
    disconnect() {}
  }
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    ResizeObserver: FakeResizeObserver,
    sessionStorage: dom.window.sessionStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => root!.unmount());
    root = undefined;
  }
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

const strings = createStrings({
  en: {
    "page.title": "Chief",
    "list.search": "Search",
    "list.pinned": "Pinned",
    "rail.empty": "No conversations yet",
    "connect.title": "Connect",
    "connect.credential": "Token",
    "connect.button": "Connect",
    "connect.pair": "Pair",
    "connect.connecting": "Connecting…",
    "connect.authRejected": "Rejected",
    "connect.listenerRefused": "Listener refused",
  },
});

const noopActions = {
  onPin: () => undefined,
  onMarkUnread: () => undefined,
  onMarkRead: () => undefined,
  onCopyLink: () => undefined,
  canPin: false,
};

test("ConversationList suppresses the empty placeholder while loading and shows it once settled empty", async () => {
  const container = installDom();
  root = createRoot(container);
  await act(async () => {
    root!.render(
      <ConversationList
        conversations={new Map()}
        channels={new Set()}
        people={new Map()}
        activity={new Map()}
        me="me"
        selected={undefined}
        strings={strings}
        onSelect={() => undefined}
        onOpenPalette={() => undefined}
        actions={noopActions}
        loading={true}
      />,
    );
  });
  expect(container.querySelector(".lg-list-empty")).toBeNull();

  await act(async () => {
    root!.render(
      <ConversationList
        conversations={new Map()}
        channels={new Set()}
        people={new Map()}
        activity={new Map()}
        me="me"
        selected={undefined}
        strings={strings}
        onSelect={() => undefined}
        onOpenPalette={() => undefined}
        actions={noopActions}
        loading={false}
      />,
    );
  });
  expect(container.querySelector(".lg-list-empty")?.textContent).toBe("No conversations yet");
});

test("HomeChannelsStore subscribes to page streams and home events in parallel", async () => {
  const started: string[] = [];
  const resolvers: Array<() => void> = [];
  const stopped: string[] = [];
  const client: PageClient = {
    async call<R>(op: string): Promise<R> {
      if (op === HomeOps.inbox) return { me: "me", conversations: [] } as R;
      return {} as R;
    },
    subscribe(stream: string) {
      started.push(stream);
      return new Promise<() => void>((resolve) => {
        resolvers.push(() => resolve(() => stopped.push(stream)));
      });
    },
    handle() {
      return () => undefined;
    },
  };
  const store = new HomeChannelsStore(client);
  const unsubscribe = store.subscribe(() => undefined);
  const boot = store.start();
  // Both subscriptions must be in flight concurrently before either resolves.
  expect(started).toContain(PAGE_CONNECTION);
  expect(started).toContain(HomeOps.events);
  for (const resolve of resolvers) resolve();
  await boot;
  unsubscribe();
  expect(stopped).toContain(PAGE_CONNECTION);
  expect(stopped).toContain(HomeOps.events);
});

test("DaemonGate holds onFirstScreen while connecting and releases on visible blocked state", async () => {
  const container = installDom();
  let readyCalls = 0;
  let rejectLoad!: (error: unknown) => void;
  const load = () =>
    new Promise<never>((_resolve, reject) => {
      rejectLoad = reject;
    });

  root = createRoot(container);
  await act(async () => {
    root!.render(
      <DaemonGate source={{ kind: "host", load }} strings={strings} onFirstScreen={() => (readyCalls += 1)}>
        {() => <div />}
      </DaemonGate>,
    );
  });
  await settleReact();
  expect(readyCalls).toBe(0);

  await act(async () => {
    rejectLoad(pageError("cmux.host.unavailable", "daemon too old", false));
  });
  await settleReact();
  expect(readyCalls).toBe(1);
});
