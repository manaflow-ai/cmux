import { afterEach, describe, expect, test } from "bun:test";
import { applyHostThemeEvent, applyNewTabSurfaceTheme, resetSurfaceThemeForTests } from "./surfaceTheme";

describe("surfaceTheme New Tab -> Agent Chat synchronous handoff", () => {
  afterEach(() => {
    resetSurfaceThemeForTests();
    delete (globalThis as { window?: unknown }).window;
  });

  test("applies precomputed chatTheme synchronously on leave, deduplicates host echo, and restores on failed start", () => {
    const webApplied: unknown[] = [];
    const agentApplied: Record<string, unknown>[] = [];
    (globalThis as { window?: unknown }).window = {
      cmuxTheme: { apply: (value: unknown) => webApplied.push(value) },
    };

    const newTabWeb = { surfaceBackground: "rgba(20, 20, 20, 0)" };
    const newTabAgent = { pageBackground: "rgba(20, 20, 20, 0)" };
    const chatWeb = { surfaceBackground: "rgba(20, 20, 20, 1)" };
    const chatAgent = { pageBackground: "rgba(20, 20, 20, 1)" };

    // 1. Host delivers initial New Tab theme with paired precomputed chatTheme.
    applyHostThemeEvent(
      {
        web: newTabWeb,
        agent: newTabAgent,
        key: "nt-key-1",
        chatTheme: { web: chatWeb, agent: chatAgent, key: "chat-key-1" },
      },
      (agent) => agentApplied.push(agent),
    );
    expect(webApplied).toEqual([newTabWeb]);
    expect(agentApplied).toEqual([newTabAgent]);

    // 2. Frame 0 on submit: page leaves New Tab before host round-trip -> switches immediately.
    applyNewTabSurfaceTheme(false);
    expect(webApplied).toEqual([newTabWeb, chatWeb]);
    expect(agentApplied).toEqual([newTabAgent, chatAgent]);

    // 3. Host receives newTab.viewShown(false) and echoes the .agentPane theme -> idempotent no-op.
    applyHostThemeEvent({ web: chatWeb, agent: chatAgent, key: "chat-key-1" }, (agent) => agentApplied.push(agent));
    expect(webApplied).toHaveLength(2);
    expect(agentApplied).toHaveLength(2);

    // 4. Failed start returns to New Tab -> restores newTabTheme synchronously.
    applyNewTabSurfaceTheme(true);
    expect(webApplied).toEqual([newTabWeb, chatWeb, newTabWeb]);
    expect(agentApplied).toEqual([newTabAgent, chatAgent, newTabAgent]);
  });

  test("clears cached New Tab theme when user changes color theme in chat", () => {
    const webApplied: unknown[] = [];
    (globalThis as { window?: unknown }).window = {
      cmuxTheme: { apply: (value: unknown) => webApplied.push(value) },
    };

    applyHostThemeEvent({
      web: { bg: "nt" },
      agent: { bg: "nt" },
      key: "nt-1",
      chatTheme: { web: { bg: "chat-1" }, agent: { bg: "chat-1" }, key: "chat-1" },
    });
    applyNewTabSurfaceTheme(false);
    applyHostThemeEvent({ web: { bg: "chat-2" }, agent: { bg: "chat-2" }, key: "chat-2" });
    expect(webApplied).toEqual([{ bg: "nt" }, { bg: "chat-1" }, { bg: "chat-2" }]);

    // Stale newTabTheme must not override the newly selected color theme.
    applyNewTabSurfaceTheme(true);
    expect(webApplied).toHaveLength(3);
  });
});
