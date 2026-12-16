import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "../../../test/support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let createRoot: typeof import("react-dom/client").createRoot;
let ComposerPickers: typeof import("./ComposerPickers").ComposerPickers;
let clearHarnessSetup: typeof import("./harnessSetup").clearHarnessSetup;
let setNativeHost: typeof import("./native").setNativeHost;

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  scope.window = dom.window;
  scope.document = dom.window.document;
  scope.navigator = dom.window.navigator;
  scope.IS_REACT_ACT_ENVIRONMENT = true;
  for (const key of keys) {
    if (key in dom.window && scope[key] === undefined)
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
  }
  scope.requestAnimationFrame = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0);
  scope.cancelAnimationFrame = (id: number) => clearTimeout(id);
  ({ createRoot } = await import("react-dom/client"));
  ({ ComposerPickers } = await import("./ComposerPickers"));
  ({ clearHarnessSetup } = await import("./harnessSetup"));
  ({ setNativeHost } = await import("./native"));
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

// timeout: a test's wait for the picker to settle; past it the test's own assertion fails.
async function waitForCondition(check: () => void, timeoutMs = 1500): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  let lastError: unknown;
  while (Date.now() < deadline) {
    try {
      check();
      return;
    } catch (error) {
      lastError = error;
      await act(async () => {
        await new Promise((r) => setTimeout(r, 15));
      });
    }
  }
  throw lastError;
}

describe("picker in-place install routes harness.health through callNative / cmuxAcpmuxActions", () => {
  test("paneSnapshot registers harness.health in window.cmuxAcpmuxActions", () => {
    const src = readFileSync(resolve(import.meta.dir, "pane/paneSnapshot.ts"), "utf8");
    expect(src).toContain('"harness.health":');
  });

  test.each(["deepseek", "cmux"])("%s installer checks harness.health via the pane and only on a click", async (id) => {
    const cmux = id === "cmux";
    const { cloudInference } = await import("./cloudV2Inference");
    const { INSTALL_COMMANDS } = await import("./harnesses/harnessRows");
    const installed = cmux ? "codex" : "claude";
    const label = cmux ? "cmux" : "DeepSeek";
    const commands: unknown[] = [];
    if (cmux) {
      cloudInference.hear({
        "cmux.cloud": {
          inference: {
            state: "included",
            included: { plan: "free" },
            offer: [
              {
                agent: "claude",
                provider: "Particle",
                id: "included:particle-ai/particle-1",
                model: "particle-ai/particle-1",
                rank: 0,
                tier: "retained",
                name: "Particle-1",
                inference_mode: "free",
              },
            ],
          },
        },
      });
    }
    clearHarnessSetup();
    const healthCalls: Record<string, unknown>[] = [];
    const postNativeCalls: string[] = [];
    const prevActions = window.cmuxAcpmuxActions;

    setNativeHost(async (method: string, params?: Record<string, unknown>) => {
      postNativeCalls.push(method);
      if (method === "shell.run") {
        commands.push(params?.command);
        return { id: "run-1" };
      }
      if (method === "shell.read") return { output: "0.3.0-rc.2\n", next: 11, exit: { code: 0 } };
      if (method === "harness.health") {
        // Real macOS host (AgentPaneRequest+Decoding.swift) has no harness.health handler.
        throw new Error(`unknown method: ${method} (${JSON.stringify(params)})`);
      }
      return {};
    });
    window.cmuxAcpmuxActions = {
      "harness.health": async (params: Record<string, unknown>) => {
        healthCalls.push(params);
        return {
          health: {
            id: String(params.id ?? ""),
            path: "/Users/test/.local/bin/dsh",
            version: "0.3.0-rc.2",
            auth: "unknown",
            login: "dsh web",
            verdict: "ready",
          },
        };
      },
    };

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root: Root = createRoot(host);

    try {
      await act(async () => {
        root.render(
          <ComposerPickers
            snapshot={
              {
                connected: true,
                catalog: [
                  ...(cmux ? [{ id: "cloud-v2", name: "Cloud", models: [] }] : []),
                  {
                    id: installed,
                    name: cmux ? "Codex" : "Claude Code",
                    kind: "acp",
                    models: [{ id: "claude-opus-5-5", name: "Opus 5.5" }],
                  },
                ],
                summary: { sessionId: "s1", harness: installed, model: "claude-opus-5-5" },
                rows: [],
                sessions: [],
                queue: [],
              } as never
            }
            pickerCatalog={
              {
                harnesses: [
                  {
                    id: installed,
                    acpmuxHarness: installed,
                    name: cmux ? "Codex" : "Claude Code",
                    installed: true,
                    pickable: true,
                    models: [{ id: "claude-opus-5-5", name: "Opus 5.5", efforts: [] }],
                  },
                  {
                    id: "deepseek",
                    name: "DeepSeek",
                    installed: false,
                    pickable: true,
                    docsUrl: "https://deepseek.com",
                    models: [],
                  },
                ],
              } as never
            }
            harnessesListed
            setupPollMs={10}
            onModel={() => undefined}
            onMode={() => Promise.resolve()}
            onEffort={() => undefined}
            onHarness={() => undefined}
          />,
        );
      });

      const modelButton = Array.from(host.querySelectorAll<HTMLButtonElement>("button")).find((b) =>
        b.textContent?.includes("Opus 5.5"),
      );
      expect(modelButton).toBeTruthy();
      await act(async () => {
        modelButton!.click();
      });

      let missingTab: HTMLElement | undefined;
      await waitForCondition(() => {
        missingTab = Array.from(document.querySelectorAll<HTMLElement>("[role='tab']")).find(
          (n) => n.textContent?.includes(label) || n.getAttribute("aria-label")?.includes(label),
        );
        expect(missingTab).toBeTruthy();
      });
      await act(async () => {
        missingTab!.click();
      });

      let installBtn: HTMLElement | undefined;
      await waitForCondition(() => {
        installBtn = Array.from(
          document.querySelectorAll<HTMLElement>("[role='menuitem'], [role='option'], button, .acpmux-cols-row"),
        ).find((n) => n.textContent?.trim() === "Install…");
        if (!installBtn) throw new Error(`no install btn; body=${document.body.textContent?.slice(0, 400)}`);
      }, 400);
      expect(commands).toEqual([]);
      if (cmux) expect(document.body.textContent).toContain("Claude Code");
      await act(async () => {
        installBtn!.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0 }));
        installBtn!.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, button: 0 }));
        installBtn!.click();
      });

      await waitForCondition(() => {
        if (healthCalls.length === 0) {
          throw new Error(
            `no healthCalls; postNativeCalls=${JSON.stringify(postNativeCalls)}; body=${document.body.textContent?.slice(0, 300)}`,
          );
        }
      }, 400);

      expect(healthCalls[0]).toEqual({ id, refresh: true, rescan: true });
      expect(commands).toEqual([INSTALL_COMMANDS[cmux ? "claude" : id]]);
      expect(postNativeCalls).not.toContain("harness.health");
      expect(document.body.textContent ?? "").not.toContain("Couldn't set up DeepSeek");
    } finally {
      await act(async () => {
        root.unmount();
      });
      host.remove();
      clearHarnessSetup();
      cloudInference.resetForTests();
      setNativeHost(undefined);
      window.cmuxAcpmuxActions = prevActions;
    }
  });
});
