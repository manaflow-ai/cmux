import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { setChipHost } from "../chips/host";
import { ArtifactContext } from "./artifactPreview";
import { RenderCard } from "./RenderCard";
import { RenderActionContext } from "./renderFrame";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "cmux-page://cmux.agent/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    location: win.location,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  setChipHost(undefined);
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("RenderCard openArtifact async lifecycle guards", () => {
  test("deduplicates same-tick openArtifact reads, recovers on rejection, and ignores post-unmount settlement under StrictMode", async () => {
    const loads: string[] = [];
    const opened: unknown[] = [];
    let resolveLoad!: (value: unknown) => void;
    let rejectLoad!: (error: Error) => void;
    setChipHost((method, params) => {
      if (method === "render.load") {
        loads.push(String((params as { path?: string }).path));
        return new Promise((resolve, reject) => {
          resolveLoad = resolve;
          rejectLoad = reject;
        });
      }
      return Promise.resolve(undefined);
    });

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <ArtifactContext.Provider value={(artifact) => opened.push(artifact)}>
            <RenderActionContext.Provider value={{ sessionId: "s1" }}>
              <RenderCard call={{ title: "Demo", html: "", path: "/tmp/demo.html" }} />
            </RenderActionContext.Provider>
          </ArtifactContext.Provider>
        </StrictMode>,
      );
    });

    const openBtn = container.querySelector<HTMLButtonElement>("button.cv-iconbtn--compact")!;
    expect(openBtn).not.toBeNull();

    // Same-tick double click fires render.load only once
    await act(async () => {
      openBtn.click();
      openBtn.click();
    });
    expect(loads).toEqual(["/tmp/demo.html"]);

    // Rejection releases openingRef cleanly so a retry works
    await act(async () => {
      rejectLoad(new Error("read failed"));
      await Promise.resolve();
    });
    expect(opened).toEqual([]);

    // Second click starts a fresh read, then unmounting before settlement suppresses stale open()
    await act(async () => {
      openBtn.click();
    });
    expect(loads).toEqual(["/tmp/demo.html", "/tmp/demo.html"]);
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      resolveLoad({ html: "<h1>Stale</h1>" });
      await Promise.resolve();
    });
    expect(opened).toEqual([]);
  });
});
