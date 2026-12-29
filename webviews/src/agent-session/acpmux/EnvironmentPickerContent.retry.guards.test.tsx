import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { cloudMachineRowId, routeCloudMachines } from "./cloudMachines";
import { EnvironmentPickerContent } from "./EnvironmentPickerContent";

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
    HTMLInputElement: win.HTMLInputElement,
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
  routeCloudMachines(undefined);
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

describe("EnvironmentPickerContent cloud retry guards", () => {
  test("deduplicates same-tick cloud retry clicks and recovers busy state on rejection under StrictMode", async () => {
    let retries = 0;
    let rejectRetry!: (err: Error) => void;
    routeCloudMachines(() => {
      retries += 1;
      return new Promise<unknown>((_resolve, reject) => {
        rejectRetry = reject;
      });
    });

    const environments = [
      { id: "local", label: "This Mac", kind: "local" as const, connected: true },
      {
        id: cloudMachineRowId("m1"),
        label: "Cloud VM",
        kind: "cloud" as const,
        connected: true,
        cloudMachine: { id: "m1", name: "Cloud VM", stage: "running" },
      },
    ];

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <EnvironmentPickerContent
            initialOpen
            label="Environment"
            menu="environment"
            value="This Mac"
            face={<span>This Mac</span>}
            environments={environments as unknown as Parameters<typeof EnvironmentPickerContent>[0]["environments"]}
            current="local"
            onPick={() => {}}
            cloudLastSeenAt={Date.now() - 60_000}
            rows="machines"
            lastSeenLook="banner"
          />
        </StrictMode>,
      );
    });

    const retryBtn = document.body.querySelector<HTMLButtonElement>(".acpmux-env-last-seen-retry")!;
    expect(retryBtn).not.toBeNull();
    const before = retries;

    // Same-tick double click triggers only one retryCloudMachines call
    await act(async () => {
      retryBtn.click();
      retryBtn.click();
    });
    expect(retries - before).toBe(1);
    expect(retryBtn.disabled).toBe(true);

    // Rejection releases disabled state cleanly so user can retry again
    await act(async () => {
      rejectRetry(new Error("offline"));
      await Promise.resolve();
    });
    expect(retryBtn.disabled).toBe(false);
  });
});
