import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { TurnActionsContext } from "./turnActions";
import { TurnFooter } from "./TurnRows";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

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

describe("TurnFooter retry and compact same-tick guards", () => {
  test("deduplicates same-tick Retry and Compact clicks and recovers from Compact rejection under StrictMode", async () => {
    let retryCount = 0;
    let compactCount = 0;
    let resolveRetry!: () => void;
    let rejectCompact!: (err: Error) => void;

    const row = {
      id: "r1",
      kind: "turnSummary",
      status: "failed",
      text: "",
      error: "context length exceeded",
      prompt: "hello",
      retryRowId: "u1",
      retryable: true,
      version: 1,
    } as unknown as AcpmuxRow;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <TurnActionsContext.Provider
            value={{
              retryFailed: () => {
                retryCount += 1;
                return new Promise<undefined>((resolve) => {
                  resolveRetry = () => resolve(undefined);
                });
              },
              compact: () => {
                compactCount += 1;
                return new Promise<void>((_resolve, reject) => {
                  rejectCompact = reject;
                });
              },
            }}
          >
            <TurnFooter row={row} />
          </TurnActionsContext.Provider>
        </StrictMode>,
      );
    });

    const buttons = [...container.querySelectorAll<HTMLButtonElement>(".cv-turn-error__actions button")];
    const compactBtn = buttons.find((b) => /compact/i.test(b.textContent ?? ""))!;
    const retryBtn = buttons.find((b) => /retry|try again/i.test(b.textContent ?? ""))!;
    expect(compactBtn).toBeDefined();
    expect(retryBtn).toBeDefined();

    // Same-tick double click on Retry sends only one paid retry request
    await act(async () => {
      retryBtn.click();
      retryBtn.click();
    });
    expect(retryCount).toBe(1);

    // Same-tick double click on Compact sends only one /compact and recovers on rejection
    await act(async () => {
      compactBtn.click();
      compactBtn.click();
    });
    expect(compactCount).toBe(1);
    expect(compactBtn.disabled).toBe(true);

    await act(async () => {
      rejectCompact(new Error("compact failed"));
      resolveRetry();
      await Promise.resolve();
    });
    expect(compactBtn.disabled).toBe(false);
  });
});
