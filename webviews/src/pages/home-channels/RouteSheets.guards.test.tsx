import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { RouteSheets } from "./RouteSheets";
import type { HomeSheets, SheetsSnapshot } from "./sheets";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 0;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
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

describe("RouteSheets ArchiveChiefSheet async guards", () => {
  test("deduplicates same-tick archive confirms and recovers busy state on rejection under StrictMode", async () => {
    const archived: string[] = [];
    let rejectArchive!: (err: Error) => void;
    const sheets = {
      archiveChief: (id: string) => {
        archived.push(id);
        return new Promise<void>((_resolve, reject) => {
          rejectArchive = reject;
        });
      },
      close: () => {},
    } as unknown as HomeSheets;

    const chief = { id: "chief-1", name: "Ops Chief" };
    const state = {
      ready: true,
      route: { kind: "archiveChief", chief: "chief-1" },
      capabilities: { start: true, invite: true, chiefs: true },
      chiefs: new Map([["chief-1", chief]]),
      chiefGrants: true,
      pictures: new Map(),
      canCreateChief: true,
    } as unknown as SheetsSnapshot;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <RouteSheets sheets={sheets} state={state} strings={strings} conversations={new Map()} />
        </StrictMode>,
      );
    });

    const form = document.body.querySelector<HTMLFormElement>("form.lg-form-frame")!;
    const submitBtn = document.body.querySelector<HTMLButtonElement>('button[type="submit"]')!;
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(archived).toEqual(["chief-1"]);
    expect(submitBtn.disabled).toBe(true);

    await act(async () => {
      rejectArchive(new Error("archive failed"));
      await Promise.resolve();
    });
    expect(submitBtn.disabled).toBe(false);
  });
});
