// Live `cmux.cloud.port.changed` continuity and one-click re-forward in the Cloud page:
// when a machine link drops, active forwards immediately switch to Disconnected, dead browser
// proxy routes clear without re-selecting the machine, and clicking Forward port re-opens the
// tunnel preserving its original scheme.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { createStrings } from "../shared/i18n";
import { pageError } from "../shared/pageClient";
import { CloudPage } from "./CloudPage";
import table from "./generated/strings.json";
import { MockCloudProvider } from "./mockProvider";
import { CloudOps } from "./ops";
import { CloudStore } from "./store";
import { teardownDom } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
const globals = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, replacements);
dom.window.HTMLElement.prototype.scrollIntoView = () => undefined;

const { createRoot } = await import("react-dom/client");
const strings = createStrings(table);
const settle = async () => {
  for (let i = 0; i < 16; i++) await Promise.resolve();
};

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope: globals });
});

async function render(store: CloudStore) {
  const rootElement = document.createElement("div");
  document.body.append(rootElement);
  const root = createRoot(rootElement);
  await act(async () => root.render(<CloudPage store={store} strings={strings} />));
  const unmount = async () => {
    await act(async () => root.unmount());
    rootElement.remove();
  };
  return { rootElement, unmount };
}

test("link drop marks forwarded ports disconnected live, clears dead browser route, and reconnects preserving scheme", async () => {
  const provider = new MockCloudProvider();
  const machine = provider.machines[0].id;
  const store = new CloudStore(provider);
  const page = await render(store);
  try {
    await act(settle);
    await act(async () => {
      await store.select(machine);
      await store.detail.forwardPort(machine, 3000, "https");
      await store.detail.openBrowser(machine, 3000, provider.machines[0].name ?? "dev");
      await settle();
    });

    const beforeLocal = page.rootElement.querySelector(".cloud-forward-local")?.textContent;
    expect(beforeLocal).toMatch(/^127\.0\.0\.1:\d+$/);
    expect(page.rootElement.querySelector(".forward-up")?.textContent).toBe("Active");
    expect(page.rootElement.querySelector(".cloud-forward-reconnect")).toBeNull();
    expect(page.rootElement.querySelector(".cloud-browser-route")).not.toBeNull();

    // Link drops while the same machine stays selected: no re-selection needed.
    await act(async () => {
      provider.dropMachineLink(machine);
      await settle();
    });

    expect(page.rootElement.querySelector(".forward-down")?.textContent).toContain("Disconnected");
    expect(page.rootElement.querySelector(".forward-down")?.textContent).toContain("the link to the machine went down");
    expect(page.rootElement.querySelector(".cloud-browser-route")).toBeNull();
    const reconnect = page.rootElement.querySelector<HTMLButtonElement>(".cloud-forward-reconnect");
    expect(reconnect).not.toBeNull();
    expect(reconnect?.textContent).toBe("Forward port");

    // One-click reconnect preserves the original https scheme and restores Active with a fresh localPort.
    await act(async () => {
      reconnect!.click();
      await settle();
    });

    const forwardCalls = provider.calls.filter((call) => call.op === CloudOps.portForward);
    expect(forwardCalls.at(-1)?.params).toMatchObject({ machine, port: 3000, scheme: "https" });
    expect(page.rootElement.querySelector(".forward-up")?.textContent).toBe("Active");
    expect(page.rootElement.querySelector(".cloud-forward-reconnect")).toBeNull();
    const afterLocal = page.rootElement.querySelector(".cloud-forward-local")?.textContent;
    expect(afterLocal).toMatch(/^127\.0\.0\.1:\d+$/);
    expect(afterLocal).not.toBe(beforeLocal);

    // A stale generation-1 down event arriving late must never downgrade the active generation-2 forward.
    await act(async () => {
      provider.emitPortChanged({
        machine,
        kind: "forward",
        port: 3000,
        host: "127.0.0.1",
        localPort: Number(beforeLocal!.split(":")[1]),
        scheme: "https",
        generation: 1,
        state: "down",
        reason: "stale drop",
      });
      await settle();
    });
    expect(page.rootElement.querySelector(".forward-up")?.textContent).toBe("Active");
    expect(page.rootElement.querySelector(".cloud-forward-reconnect")).toBeNull();
  } finally {
    await page.unmount();
  }
});

test("older hosts without cmux.cloud.port.changed degrade gracefully with no error banner", async () => {
  class OlderHostProvider extends MockCloudProvider {
    override async subscribe<E>(stream: string, onEvent: (data: E, seq: number) => void): Promise<() => void> {
      if (stream === CloudOps.portChanged) throw pageError("cmux.protocol.unknown_op", stream);
      return super.subscribe(stream, onEvent);
    }
  }
  const provider = new OlderHostProvider();
  const machine = provider.machines[0].id;
  const store = new CloudStore(provider);
  const page = await render(store);
  try {
    await act(settle);
    await act(async () => {
      await store.select(machine);
      await store.detail.forwardPort(machine, 5173);
      await settle();
    });
    expect(store.getSnapshot().error).toBeUndefined();
    expect(page.rootElement.querySelector(".forward-up")?.textContent).toBe("Active");
  } finally {
    await page.unmount();
  }
});
