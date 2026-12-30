// l10n-allow-file: regression tests for Frame-1 chat-switch resets on backgroundNotice and Inspector/overlays.
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
const scope = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { useBackgroundNotice } = await import("../src/agent-session/acpmux/conversation/backgroundNotice");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

test("useBackgroundNotice clears an active notice synchronously on Frame 1 of a switched chat and renders once on idle switch", async () => {
  let renders = 0;
  const seen: { sessionId: string; notice: string | undefined }[] = [];
  let trackFn: ((request: Promise<unknown> | undefined) => void) | undefined;

  function View({ sessionId }: { sessionId: string }) {
    renders += 1;
    const { notice, track } = useBackgroundNotice(sessionId);
    trackFn = track;
    seen.push({ sessionId, notice });
    return null;
  }

  const root = createRoot(dom.window.document.getElementById("root")!);
  try {
    await act(async () => root.render(<View sessionId="bn-chat-a" />));
    // Idle switch with no notice renders once.
    const beforeIdle = renders;
    await act(async () => root.render(<View sessionId="bn-chat-b" />));
    expect(renders - beforeIdle).toBe(1);
    expect(seen.at(-1)).toEqual({ sessionId: "bn-chat-b", notice: undefined });

    // Trigger a notice on chat B.
    await act(async () => {
      trackFn?.(Promise.resolve({ backgrounded: true }));
      await Promise.resolve();
    });
    expect(seen.at(-1)).toEqual({ sessionId: "bn-chat-b", notice: "moved" });

    // Switching to chat C immediately reads notice=undefined on render 1 (no 1-frame stale banner flash).
    seen.length = 0;
    await act(async () => root.render(<View sessionId="bn-chat-c" />));
    expect(seen[0]).toEqual({ sessionId: "bn-chat-c", notice: undefined });

    // Switching back to chat B stays cleared in 1 render.
    const beforeBack = renders;
    seen.length = 0;
    await act(async () => root.render(<View sessionId="bn-chat-b" />));
    expect(renders - beforeBack).toBe(1);
    expect(seen).toEqual([{ sessionId: "bn-chat-b", notice: undefined }]);
  } finally {
    await act(async () => root.unmount());
  }
});
