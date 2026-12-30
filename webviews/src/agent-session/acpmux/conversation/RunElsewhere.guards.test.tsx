import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import { RunElsewhereBelow, RunElsewhereChip } from "./RunElsewhere";
import { RunElsewhereContext, RunElsewhereStore, type RunElsewhere, type RunPlan } from "./runElsewhereModel";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const PLAN: RunPlan = {
  eligible: true,
  machines: [
    { name: "big-box", ok: true, cpus: 32, memoryGb: 64 },
    { name: "bigger-box", ok: true, cpus: 64, memoryGb: 128 },
  ],
  tree: {
    origin: "git@github.com:org/repo.git",
    base: "abcdef1234567890",
    prefix: "",
    files: [
      { path: "src/app.ts", bytes: 120, secret: false },
      { path: ".env", bytes: 40, secret: true },
    ],
    untracked: [],
    untrackedTotal: 0,
    patchBytes: 120,
    digest: "sha256:1234",
  },
} as unknown as RunPlan;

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

describe("RunElsewhere chip/panel key guards and start lifecycle", () => {
  test("chip ignores IME/modified/defaultPrevented keys and deduplicates same-tick plan requests", async () => {
    const store = new RunElsewhereStore();
    const planReq = deferred<RunPlan>();
    let planCalls = 0;
    const runs: RunElsewhere = {
      store,
      client: {
        plan: () => {
          planCalls += 1;
          return planReq.promise;
        },
        start: async () => ({ id: "task-1" }),
        output: async () => ({ data: "", nextByte: 0, state: "running" }),
        stop: async () => undefined,
      },
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <RunElsewhereContext.Provider value={runs}>
            <RunElsewhereChip
              toolCallId="tc-1"
              kind="execute"
              command="cargo build"
              startedAt={0}
              running
              now={() => 60_000}
            />
          </RunElsewhereContext.Provider>
        </StrictMode>,
      );
    });

    const chip = container.querySelector<HTMLElement>(".cv-run-elsewhere-chip")!;
    expect(chip).toBeTruthy();

    await act(async () => {
      chip.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      chip.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      chip.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      chip.dispatchEvent(keyEvent(" ", { shiftKey: true }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      chip.dispatchEvent(prevented);
    });
    expect(planCalls).toBe(0);

    // Same-tick double activation only starts one plan request.
    await act(async () => {
      chip.dispatchEvent(keyEvent("Enter"));
      chip.dispatchEvent(keyEvent("Enter"));
    });
    expect(planCalls).toBe(1);
    expect(store.get("tc-1")?.phase).toBe("loading");
  });

  test("panel guards Escape, deduplicates same-tick start, and does not resurrect closed panel on late settle", async () => {
    const store = new RunElsewhereStore();
    const startReq = deferred<{ id: string }>();
    let startCalls = 0;
    const runs: RunElsewhere = {
      store,
      client: {
        plan: async () => PLAN,
        start: () => {
          startCalls += 1;
          return startReq.promise;
        },
        output: async () => ({ data: "", nextByte: 0, state: "running" }),
        stop: async () => undefined,
      },
    };
    store.set("tc-2", { phase: "choosing", plan: PLAN, machine: "big-box", send: [] });

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <RunElsewhereContext.Provider value={runs}>
            <RunElsewhereBelow toolCallId="tc-2" command="cargo build" />
          </RunElsewhereContext.Provider>
        </StrictMode>,
      );
    });

    const form = container.querySelector<HTMLFormElement>("form.cv-run-elsewhere")!;
    expect(form).toBeTruthy();

    // IME, modified, and defaultPrevented Escape must not close the panel.
    await act(async () => {
      form.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      form.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      form.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      form.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      form.dispatchEvent(prevented);
    });
    expect(store.get("tc-2")?.phase).toBe("choosing");

    // Same-tick double submit only fires one client.start call.
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });
    expect(startCalls).toBe(1);

    // Plain Escape closes the panel while start is still in flight.
    await act(async () => {
      const esc = keyEvent("Escape");
      form.dispatchEvent(esc);
      expect(esc.defaultPrevented).toBe(true);
    });
    expect(store.get("tc-2")).toBeUndefined();

    // Late resolution from the cancelled start must NOT resurrect the closed panel.
    await act(async () => {
      startReq.resolve({ id: "task-stale" });
      await Promise.resolve();
    });
    expect(store.get("tc-2")).toBeUndefined();
  });

  test("panel locks machine and secret controls while starting so an in-flight start always transitions to running", async () => {
    const store = new RunElsewhereStore();
    const startReq = deferred<{ id: string }>();
    const runs: RunElsewhere = {
      store,
      client: {
        plan: async () => PLAN,
        start: () => startReq.promise,
        output: async () => ({ data: "", nextByte: 0, state: "running" }),
        stop: async () => undefined,
      },
    };
    store.set("tc-3", { phase: "choosing", plan: PLAN, machine: "big-box", send: [] });

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <RunElsewhereContext.Provider value={runs}>
            <RunElsewhereBelow toolCallId="tc-3" command="cargo build" />
          </RunElsewhereContext.Provider>
        </StrictMode>,
      );
    });

    const form = container.querySelector<HTMLFormElement>("form.cv-run-elsewhere")!;
    await act(async () => {
      form.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
    });

    const secondRadio = container.querySelector<HTMLInputElement>('input[type="radio"][value="bigger-box"]')!;
    const secretBox = container.querySelector<HTMLInputElement>('input[type="checkbox"][aria-label=".env"]')!;
    expect(secondRadio.disabled).toBe(true);
    expect(secretBox.disabled).toBe(true);

    // Attempting to fire change events while starting must not mutate state or drop the in-flight run.
    await act(async () => {
      secondRadio.dispatchEvent(new window.Event("change", { bubbles: true }));
      secretBox.dispatchEvent(new window.Event("change", { bubbles: true }));
    });

    await act(async () => {
      startReq.resolve({ id: "task-3" });
      await Promise.resolve();
    });
    expect(store.get("tc-3")).toMatchObject({ phase: "running", machine: "big-box", taskId: "task-3" });
  });
});
