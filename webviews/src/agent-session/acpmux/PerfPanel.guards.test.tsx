import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { PerfPanel } from "./PerfPanel";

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

describe("PerfPanel async toggle and copyDiagnosis guards", () => {
  test("deduplicates same-tick toggle and copyDiagnosis and ignores post-unmount settlement under StrictMode", async () => {
    const ops: string[] = [];
    let resolveToggle!: (value: unknown) => void;
    let resolveSnap!: (value: unknown) => void;
    const reporterStates: boolean[] = [];
    const reporter = {
      setOn: (value: boolean) => {
        reporterStates.push(value);
      },
    } as unknown as Parameters<typeof PerfPanel>[0]["reporter"];

    const send: Parameters<typeof PerfPanel>[0]["send"] = (params) => {
      ops.push(String(params.op));
      if (params.op === "status") return Promise.resolve({ on: true, seq: 0 });
      if (params.op === "read") return new Promise(() => {});
      if (params.op === "off") {
        return new Promise((resolve) => {
          resolveToggle = resolve;
        });
      }
      if (params.op === "snapshot") {
        return new Promise((resolve) => {
          resolveSnap = resolve;
        });
      }
      return Promise.resolve({ on: false, events: [] });
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <PerfPanel send={send} reporter={reporter} page={() => ({})} copy={async () => true} />
        </StrictMode>,
      );
    });
    await act(async () => {
      await Promise.resolve();
    });

    const toggleEl = container.querySelector<HTMLElement>('[role="switch"]')!;
    const copyBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
      (b) => b.getAttribute("role") !== "switch",
    )!;
    expect(toggleEl).not.toBeNull();
    expect(copyBtn).not.toBeNull();

    // Same-tick double click on switch and copyDiagnosis fires each op once
    await act(async () => {
      toggleEl.click();
      toggleEl.click();
      copyBtn.click();
      copyBtn.click();
    });
    expect(ops.filter((op) => op === "off")).toHaveLength(1);
    expect(ops.filter((op) => op === "snapshot")).toHaveLength(1);

    // Unmount before settlement must settle cleanly without errors
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      resolveToggle({ on: false });
      resolveSnap({ ok: true });
      await Promise.resolve();
    });
    expect(reporterStates.at(-1)).toBe(false);
  });
});
