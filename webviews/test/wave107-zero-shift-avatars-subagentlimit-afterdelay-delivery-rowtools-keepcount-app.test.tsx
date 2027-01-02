import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { AvatarContext, useAvatarPicture } = await importWithDom(() => import("../src/pages/home-channels/avatars"));
const { useLinkDownSaid } = await importWithDom(() => import("../src/agent-session/acpmux/afterDelay"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

async function flush() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function createHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  const virtualConsole = new VirtualConsole();
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole,
  });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Node: dom.window.Node,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(globals).map((k) => [k, Object.prototype.hasOwnProperty.call(scope, k), scope[k]] as const);
  for (const [k, v] of Object.entries(globals)) scope[k] = v;
});

afterEach(async () => {
  for (const entry of activeRoots.splice(0)) {
    await act(async () => {
      entry.root.unmount();
    });
    entry.host.remove();
  }
  dom.window.document.body.innerHTML = "";
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 107 zero-shift pre-paint hook resets", () => {
  test("useAvatarPicture resets to null synchronously on frame 0 when participant changes", async () => {
    const renders: Array<{ id: string | undefined; pic: string | null }> = [];
    let resolveB!: (url: string | null) => void;
    const service = {
      watch: () => () => {},
      picture: (id: string) => {
        if (id === "alice") return Promise.resolve("https://example.com/alice.png");
        return new Promise<string | null>((resolve) => {
          resolveB = resolve;
        });
      },
    } as never;

    function Probe({ id }: { id: string | undefined }) {
      const pic = useAvatarPicture(id);
      renders.push({ id, pic });
      return <div>{pic ?? "initials"}</div>;
    }

    const { root } = createHost();
    await act(async () => {
      root.render(
        <AvatarContext.Provider value={service}>
          <Probe id="alice" />
        </AvatarContext.Provider>,
      );
    });
    await flush();
    expect(renders.at(-1)).toEqual({ id: "alice", pic: "https://example.com/alice.png" });

    renders.length = 0;
    await act(async () => {
      root.render(
        <AvatarContext.Provider value={service}>
          <Probe id="bob" />
        </AvatarContext.Provider>,
      );
    });
    // Must not keep alice photo on committed frame 0 for bob
    expect(renders.at(-1)).toEqual({ id: "bob", pic: null });
    resolveB("https://example.com/bob.png");
    await flush();
    expect(renders.at(-1)).toEqual({ id: "bob", pic: "https://example.com/bob.png" });
  });

  test("useLinkDownSaid clears synchronously on frame 0 when link recovers (down -> false)", async () => {
    const renders: Array<{ down: boolean; said: boolean }> = [];
    function Probe({ down }: { down: boolean }) {
      const said = useLinkDownSaid(down, Date.now() - 60_000, 100);
      renders.push({ down, said });
      return <div>{String(said)}</div>;
    }

    const { root } = createHost();
    await act(async () => {
      root.render(<Probe down={true} />);
    });
    await flush();
    expect(renders.at(-1)?.said).toBe(true);

    renders.length = 0;
    await act(async () => {
      root.render(<Probe down={false} />);
    });
    expect(renders.at(-1)).toEqual({ down: false, said: false });
  });
});
