// l10n-allow-file: verifies Frame-1 synchronous reset across reused card/menu components with zero post-paint stale flashes.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import React, { act, useLayoutEffect } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact, teardownDom } from "./support/domTeardown";
import { SecretCard } from "../src/agent-session/acpmux/SecretCard";
import { ElevationCard } from "../src/agent-session/acpmux/ElevationCard";
import { useAccountList } from "../src/agent-session/acpmux/quickModelMenuModel";
import type { ChatAccountList, ChatAccounts } from "../src/agent-session/acpmux/chatAccounts";
import { RenderCard } from "../src/agent-session/acpmux/conversation/RenderCard";
import {
  ranRenders,
  rememberRanRender,
  renderRunKey,
  RenderActionContext,
} from "../src/agent-session/acpmux/conversation/renderFrame";
import { StopButton } from "../src/agent-session/acpmux/session-info/TasksSection";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "cmux-page://cmux.agent/" });
const scope = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  location: dom.window.location,
  navigator: dom.window.navigator,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  Event: dom.window.Event,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

let root: Root | null = null;
let container: HTMLDivElement | null = null;

beforeAll(() => {
  container = document.createElement("div");
  document.body.append(container);
});

afterEach(async () => {
  if (root) {
    await act(async () => root?.unmount());
    root = null;
  }
  if (container) container.innerHTML = "";
  await settleReact();
});

afterAll(async () => {
  container?.remove();
  await teardownDom(saved, { window: dom.window, scope });
});

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
  setter.call(input, value);
  input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
}

describe("Frame-1 synchronous state resets (zero post-paint stale flashes)", () => {
  test("SecretCard clears typed secret, keep checkbox, and refused state synchronously on Frame 1 of a new ask", async () => {
    const layoutSnapshots: { value: string; invalid: string | null; checked: boolean }[] = [];
    function Probe({ askId }: { askId: string }) {
      useLayoutEffect(() => {
        const input = container!.querySelector<HTMLInputElement>('input[type="password"]');
        const check = container!.querySelector<HTMLInputElement>('input[type="checkbox"]');
        if (input && check) {
          layoutSnapshots.push({
            value: input.value,
            invalid: input.getAttribute("aria-invalid"),
            checked: check.checked,
          });
        }
      });
      return (
        <SecretCard
          ask={{ secretId: askId, name: `KEY_${askId}`, reason: "Needed" }}
          agent="Claude"
          onAnswer={() => Promise.reject(new Error("rejected"))}
        />
      );
    }

    root = createRoot(container!);
    await act(async () => root!.render(<Probe askId="sec-a" />));

    const input = container!.querySelector<HTMLInputElement>('input[type="password"]')!;
    const check = container!.querySelector<HTMLInputElement>('input[type="checkbox"]')!;
    const form = container!.querySelector("form")!;
    await act(async () => {
      setInputValue(input, "super-secret-value");
      check.click();
    });
    await act(async () => {
      form.dispatchEvent(new dom.window.Event("submit", { bubbles: true, cancelable: true }));
      await Promise.resolve();
    });
    expect({
      value: input.value,
      invalid: input.getAttribute("aria-invalid"),
      checked: check.checked,
    }).toEqual({ value: "super-secret-value", invalid: "true", checked: true });

    // Switching to sec-b must commit empty value, valid state, and unchecked keep on Frame 1
    // (useLayoutEffect runs before paint and before any post-paint useEffect).
    layoutSnapshots.length = 0;
    await act(async () => root!.render(<Probe askId="sec-b" />));
    expect(layoutSnapshots[0]).toEqual({ value: "", invalid: "false", checked: false });
  });

  test("ElevationCard clears typed sudo password and refused state synchronously on Frame 1 of a new ask", async () => {
    const layoutSnapshots: { value: string; invalid: string | null }[] = [];
    function Probe({ askId }: { askId: string }) {
      useLayoutEffect(() => {
        const input = container!.querySelector<HTMLInputElement>('input[type="password"]');
        if (input) {
          layoutSnapshots.push({ value: input.value, invalid: input.getAttribute("aria-invalid") });
        }
      });
      return (
        <ElevationCard
          ask={{
            secretId: askId,
            name: "SUDO_PASSWORD",
            reason: "Install package",
            elevation: { host: "local", argv: ["apt", "update"], timeoutSecs: 60 },
          }}
          agent="Antigravity"
          onAnswer={() => Promise.reject(new Error("wrong password"))}
        />
      );
    }

    root = createRoot(container!);
    await act(async () => root!.render(<Probe askId="elev-a" />));
    const input = container!.querySelector<HTMLInputElement>('input[type="password"]')!;
    const form = container!.querySelector("form")!;
    await act(async () => {
      setInputValue(input, "root-pass");
    });
    await act(async () => {
      form.dispatchEvent(new dom.window.Event("submit", { bubbles: true, cancelable: true }));
      await Promise.resolve();
    });
    expect({ value: input.value, invalid: input.getAttribute("aria-invalid") }).toEqual({
      value: "root-pass",
      invalid: "true",
    });

    layoutSnapshots.length = 0;
    await act(async () => root!.render(<Probe askId="elev-b" />));
    expect(layoutSnapshots[0]).toEqual({ value: "", invalid: "false" });
  });

  test("useAccountList clears previous chat accounts synchronously on Pass 1 with 1 render on idle switches", async () => {
    const seen: { sessionId: string; active: string | undefined; picked: boolean; switchFailed: boolean }[] = [];
    let renders = 0;
    let pickFn: ((routeId: string | null) => Promise<boolean>) | undefined;
    const chatList = (active: string): ChatAccountList => ({
      family: "gemini",
      active,
      scope: "chat",
      accounts: [{ id: active, name: active, kind: "gemini" }],
    });
    const accounts: ChatAccounts = {
      list: async (sid) => chatList(`route-${sid}`),
      set: async () => {
        throw new Error("refused");
      },
    };
    function View({ sessionId, open }: { sessionId: string; open: boolean }) {
      renders += 1;
      const model = useAccountList(open, { sessionId, accounts, family: "gemini" });
      pickFn = model.pick;
      seen.push({
        sessionId,
        active: model.list?.active,
        picked: model.picked,
        switchFailed: model.switchFailed,
      });
      return null;
    }

    root = createRoot(container!);
    await act(async () => root!.render(<View sessionId="chat-1" open={false} />));
    // Idle switch while menu never loaded: 1 render.
    const beforeIdle = renders;
    await act(async () => root!.render(<View sessionId="chat-2" open={false} />));
    expect(renders - beforeIdle).toBe(1);

    // Open menu on chat-2, load accounts, and trigger a refused pick.
    await act(async () => root!.render(<View sessionId="chat-2" open={true} />));
    expect(seen.at(-1)?.active).toBe("route-chat-2");
    await act(async () => {
      await pickFn?.("route-other");
    });
    expect(seen.at(-1)).toMatchObject({ sessionId: "chat-2", picked: true, switchFailed: true });

    // Switching to chat-3 must NOT flash chat-2's list, picked, or switchFailed on Pass 1.
    seen.length = 0;
    await act(async () => root!.render(<View sessionId="chat-3" open={false} />));
    expect(seen[0]).toEqual({ sessionId: "chat-3", active: undefined, picked: false, switchFailed: false });
  });

  test("RenderCard clears running state synchronously on Frame 1 when switching to an unrun card", async () => {
    const layoutRunning: (string | null)[] = [];
    function Probe({ html }: { html: string }) {
      useLayoutEffect(() => {
        const card = container!.querySelector<HTMLElement>(".acpmux-render-card");
        if (card) layoutRunning.push(card.getAttribute("data-running"));
      });
      return (
        <RenderActionContext.Provider value={{ sessionId: "sess-1" }}>
          <RenderCard call={{ title: "Preview", html }} />
        </RenderActionContext.Provider>
      );
    }

    root = createRoot(container!);
    await act(async () => root!.render(<Probe html="<p>Card A</p>" />));
    expect(container!.querySelector(".acpmux-render-card")?.getAttribute("data-running")).toBe("false");

    const runBtn = Array.from(container!.querySelectorAll<HTMLButtonElement>("button")).find((btn) =>
      btn.textContent?.toLowerCase().includes("run"),
    )!;
    expect(runBtn).toBeDefined();
    await act(async () => runBtn.click());
    expect(container!.querySelector(".acpmux-render-card")?.getAttribute("data-running")).toBe("true");

    // Switching to an unrun card must commit data-running="false" on Frame 1 before paint.
    layoutRunning.length = 0;
    await act(async () => root!.render(<Probe html="<p>Card B</p>" />));
    expect(layoutRunning[0]).toBe("false");

    // Reopening a previously approved card keeps running even if ranRenders later evicts its key.
    const approvedHtml = "<p>Card Evict</p>";
    const approvedKey = renderRunKey("sess-1", approvedHtml);
    rememberRanRender(approvedKey);
    await act(async () => root!.render(<Probe html={approvedHtml} />));
    expect(container!.querySelector(".acpmux-render-card")?.getAttribute("data-running")).toBe("true");
    ranRenders.delete(approvedKey);
    await act(async () => root!.render(<Probe html={approvedHtml} />));
    expect(container!.querySelector(".acpmux-render-card")?.getAttribute("data-running")).toBe("true");
  });

  test("StopButton resets stopping/failed state synchronously on Frame 1 when reused for another task id", async () => {
    const layoutStates: { state: string | null; disabled: boolean }[] = [];
    function Probe({ id }: { id: string }) {
      useLayoutEffect(() => {
        const btn = container!.querySelector<HTMLButtonElement>("button");
        if (btn) layoutStates.push({ state: btn.getAttribute("data-state"), disabled: btn.disabled });
      });
      return <StopButton id={id} name={`Task ${id}`} stop={() => new Promise(() => undefined)} />;
    }

    root = createRoot(container!);
    await act(async () => root!.render(<Probe id="task-a" />));
    const btn = container!.querySelector<HTMLButtonElement>("button")!;
    expect({ state: btn.getAttribute("data-state"), disabled: btn.disabled }).toEqual({
      state: "idle",
      disabled: false,
    });

    await act(async () => btn.click());
    expect({ state: btn.getAttribute("data-state"), disabled: btn.disabled }).toEqual({
      state: "stopping",
      disabled: true,
    });

    // Reusing StopButton for task-b must show idle & enabled on Frame 1 before paint.
    layoutStates.length = 0;
    await act(async () => root!.render(<Probe id="task-b" />));
    expect(layoutStates[0]).toEqual({ state: "idle", disabled: false });
  });
});
