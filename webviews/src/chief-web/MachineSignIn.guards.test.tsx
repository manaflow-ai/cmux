import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../test/support/domTeardown";
import type { LoginStart } from "../agent-session/acpmux/cloudAgentLogin";
import type { MachineLoginApi, MachineLoginFinish, MachineLoginStatus } from "./machineLogin";
import { MachineSignIn } from "./MachineSignIn";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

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
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  Object.defineProperty(win, "open", { configurable: true, value: () => null });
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

describe("MachineSignIn run-switch and same-tick action guards", () => {
  test("resets login state and draft code on run switch and ignores stale run responses", async () => {
    const status1 = deferred<MachineLoginStatus>();
    const status2 = deferred<MachineLoginStatus>();
    const statusSignals: Record<string, AbortSignal[]> = { run_1: [], run_2: [] };
    const api: MachineLoginApi = {
      status: (run, signal) => {
        statusSignals[run]?.push(signal);
        return run === "run_1" ? status1.promise : status2.promise;
      },
      start: async () => {
        throw new Error("unexpected start");
      },
      finish: async () => {
        throw new Error("unexpected finish");
      },
      cancel: async () => {
        throw new Error("unexpected cancel");
      },
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <StrictMode>
          <MachineSignIn run="run_1" api={api} onExpired={() => {}} />
        </StrictMode>,
      );
    });

    await act(async () => {
      status1.resolve({
        waiting: true,
        harness: "claude",
        login: {
          loginId: "login-1",
          url: "https://example.com/auth-1",
          needsCode: true,
          userCode: "OLD-CODE",
        },
      });
      await Promise.resolve();
    });

    const input = container.querySelector<HTMLInputElement>("input[type='text']");
    expect(input).toBeTruthy();
    expect(container.textContent).toContain("OLD-CODE");

    await act(async () => {
      const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
      setter?.call(input, "secret-code-1");
      input!.dispatchEvent(new window.Event("input", { bubbles: true }));
    });
    expect(input!.value).toBe("secret-code-1");

    // Switch to run_2 while its status request is still pending.
    await act(async () => {
      root?.render(
        <StrictMode>
          <MachineSignIn run="run_2" api={api} onExpired={() => {}} />
        </StrictMode>,
      );
    });

    // Old run's login link, device code, and code input must immediately vanish.
    expect(container.querySelector("input[type='text']")).toBeNull();
    expect(container.textContent).not.toContain("OLD-CODE");
    expect(container.querySelector("section")?.getAttribute("aria-busy")).toBe("true");

    await act(async () => {
      status2.resolve({
        waiting: true,
        harness: "codex",
        login: {
          loginId: "login-2",
          url: "https://example.com/auth-2",
          needsCode: true,
          userCode: "NEW-CODE",
        },
      });
      await Promise.resolve();
    });

    const newInput = container.querySelector<HTMLInputElement>("input[type='text']");
    expect(newInput).toBeTruthy();
    expect(newInput!.value).toBe("");
    expect(container.textContent).toContain("NEW-CODE");
  });

  test("deduplicates same-tick Start/Continue/Cancel clicks while allowing Cancel during Finish", async () => {
    const startReq = deferred<LoginStart>();
    const finishReq = deferred<MachineLoginFinish>();
    const cancelReq = deferred<void>();
    let startCalls = 0;
    let finishCalls = 0;
    let cancelCalls = 0;
    const finishSignals: AbortSignal[] = [];

    const api: MachineLoginApi = {
      status: async () => ({ waiting: true, harness: "claude", login: null }),
      start: (_run, _signal) => {
        startCalls += 1;
        return startReq.promise;
      },
      finish: (_run, _loginId, _code, signal) => {
        finishCalls += 1;
        finishSignals.push(signal);
        return finishReq.promise;
      },
      cancel: () => {
        cancelCalls += 1;
        return cancelReq.promise;
      },
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <StrictMode>
          <MachineSignIn run="run_1" api={api} onExpired={() => {}} />
        </StrictMode>,
      );
      await Promise.resolve();
    });

    const startBtn = container.querySelector<HTMLButtonElement>("button.chief-web__action");
    expect(startBtn).toBeTruthy();
    await act(async () => {
      startBtn!.click();
      startBtn!.click();
    });
    expect(startCalls).toBe(1);

    await act(async () => {
      startReq.resolve({
        loginId: "login-1",
        url: "https://example.com/auth",
        needsCode: false,
      });
      await Promise.resolve();
    });

    const actionButtons = [...container.querySelectorAll<HTMLButtonElement>(".chief-machine-login__actions button")];
    const [continueBtn, cancelBtn] = actionButtons;
    expect(continueBtn).toBeTruthy();
    expect(cancelBtn).toBeTruthy();

    // Same-tick double click on Continue submits only once.
    await act(async () => {
      continueBtn!.click();
      continueBtn!.click();
    });
    expect(finishCalls).toBe(1);
    expect(finishSignals[0]!.aborted).toBe(false);

    // Cancel can still abort an in-flight finish, and double-clicking Cancel submits only once.
    await act(async () => {
      cancelBtn!.click();
      cancelBtn!.click();
    });
    expect(finishSignals[0]!.aborted).toBe(true);
    expect(cancelCalls).toBe(1);

    await act(async () => {
      cancelReq.resolve();
      await Promise.resolve();
    });
    expect(container.querySelector(".chief-machine-login__actions")).toBeNull();
  });
});
