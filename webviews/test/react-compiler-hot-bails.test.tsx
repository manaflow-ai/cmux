import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { transformSync } from "@babel/core";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import { findBails } from "../scripts/check-compiler-bails.mjs";
import { settleReact } from "./support/domTeardown";

const WEBVIEW_ROOT = path.resolve(import.meta.dir, "..");

const COMPILED_HOT_FILES = [
  "src/agent-session/acpmux/conversation/useAnchoredCollapse.ts",
  "src/agent-session/acpmux/conversation/ThoughtRow.tsx",
  "src/agent-session/acpmux/conversation/ToolRun.tsx",
  "src/agent-session/acpmux/conversation/ToolRunSteps.tsx",
  "src/agent-session/acpmux/conversation/ToolOutputBody.tsx",
  "src/agent-session/acpmux/conversation/BackgroundTaskNote.tsx",
  "src/agent-session/acpmux/conversation/Walkthrough.tsx",
  "src/agent-session/acpmux/conversation/QueuedMessageCard.tsx",
  "src/agent-session/acpmux/subagents/DisclosureRow.tsx",
  "src/agent-session/acpmux/subagents/SenderIcon.tsx",
  "src/agent-session/acpmux/subagents/SubagentDoneLine.tsx",
  "src/agent-session/acpmux/session-info/SessionInfo.tsx",
  "src/agent-session/acpmux/session-info/foldMotion.ts",
  "src/agent-session/acpmux/session-info/ChangesSection.tsx",
  "src/agent-session/acpmux/session-info/OutputsSection.tsx",
  "src/agent-session/acpmux/session-info/SourcesSection.tsx",
  "src/agent-session/acpmux/session-info/SubagentsSection.tsx",
  "src/agent-session/acpmux/session-info/TasksSection.tsx",
  "src/agent-session/acpmux/session-info/EnvironmentSection.tsx",
  "src/agent-session/acpmux/session-info/IMessageConnector.tsx",
  "src/agent-session/acpmux/session-info/native/NativeSessionInfo.tsx",
  "src/agent-session/acpmux/session-info/native/useNativeSourceFiles.ts",
] as const;

describe("React Compiler hot transcript & session-info bailout elimination", () => {
  test("every refactored hot file compiles with zero React Compiler bailouts and emits memoization slots", () => {
    for (const rel of COMPILED_HOT_FILES) {
      const abs = path.join(WEBVIEW_ROOT, rel);
      const source = readFileSync(abs, "utf8");
      expect(findBails(abs, source)).toEqual([]);
      const compiled = transformSync(source, {
        filename: abs,
        babelrc: false,
        configFile: false,
        parserOpts: { plugins: ["typescript", "jsx"] },
        plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
      });
      expect(compiled?.code ?? "").toContain("react/compiler-runtime");
      expect(compiled?.code ?? "").toMatch(/_c\(\d+\)/);
    }
  });
});

describe("behavioral equivalence of refactored hooks and components", () => {
  const scope = globalThis as Record<string, unknown>;
  const domKeys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLButtonElement",
    "Node",
    "Event",
    "MouseEvent",
    "PointerEvent",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = domKeys.map((key) => [key, Object.getOwnPropertyDescriptor(scope, key)] as const);
  let dom: JSDOM;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      HTMLElement: dom.window.HTMLElement,
      HTMLButtonElement: dom.window.HTMLButtonElement,
      Node: dom.window.Node,
      Event: dom.window.Event,
      MouseEvent: dom.window.MouseEvent,
      PointerEvent: dom.window.MouseEvent,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
  });

  afterAll(async () => {
    await settleReact();
    dom.window.close();
    for (const [key, descriptor] of saved) {
      if (descriptor) Object.defineProperty(scope, key, descriptor);
      else delete scope[key];
    }
  });

  test("useAnchoredCollapse keeps toggle/setOpen stable and invokes updated onOpenChange", async () => {
    const { useAnchoredCollapse } = await import("../src/agent-session/acpmux/conversation/useAnchoredCollapse");
    const calls: string[] = [];
    const seenToggles: Array<(...args: unknown[]) => unknown> = [];
    let latestToggle: (() => boolean) | undefined;

    function Harness({ open, label }: { open: boolean; label: string }) {
      const fold = useAnchoredCollapse({
        open,
        onOpenChange: (next) => calls.push(`${label}:${String(next)}`),
        animates: () => false,
      });
      seenToggles.push(fold.toggle);
      latestToggle = fold.toggle;
      return (
        <button type="button" ref={fold.headerRef} onClick={fold.toggle}>
          {fold.open ? "open" : "closed"}
        </button>
      );
    }

    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    await act(async () => root.render(<Harness open={false} label="v1" />));
    await act(async () => root.render(<Harness open={false} label="v2" />));
    expect(seenToggles[0]).toBe(seenToggles[1]);

    await act(async () => {
      latestToggle?.();
    });
    expect(calls).toEqual(["v2:true"]);
    act(() => root.unmount());
  });

  test("useNativeSourceFiles records open failures and clears only the retried path", async () => {
    const { useNativeSourceFiles } =
      await import("../src/agent-session/acpmux/session-info/native/useNativeSourceFiles");
    let latest: ReturnType<typeof useNativeSourceFiles> | undefined;
    const t = ((key: string) => key) as never;

    function Harness({ opener }: { opener: (p: string) => Promise<void> }) {
      latest = useNativeSourceFiles(opener, t);
      return null;
    }

    let shouldFailA = true;
    const opener = async (filePath: string) => {
      if (filePath === "/a.ts" && shouldFailA) throw new Error("boom-a");
      if (filePath === "/b.ts") throw new Error("boom-b");
    };

    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    await act(async () => root.render(<Harness opener={opener} />));
    await act(async () => {
      await latest?.open?.("/a.ts");
      await latest?.open?.("/b.ts");
    });
    expect(latest?.failures).toEqual({ "/a.ts": "boom-a", "/b.ts": "boom-b" });

    shouldFailA = false;
    await act(async () => {
      await latest?.open?.("/a.ts");
    });
    expect(latest?.failures).toEqual({ "/b.ts": "boom-b" });
    act(() => root.unmount());
  });

  test("IMessageConnector extracted action buttons dispatch perform actions and honor busy disabled state", async () => {
    const { IMessageConnector } = await import("../src/agent-session/acpmux/session-info/IMessageConnector");
    const actions: string[] = [];
    const baseView = {
      data: {
        status: "needs_automation" as const,
        sends_enabled: false,
        threads: [],
        error: null,
      },
      busy: false,
      expanded: false,
      stillTrying: false,
      toggle: () => {},
      perform: (action: string) => {
        actions.push(action);
        return Promise.resolve();
      },
    };

    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    await act(async () =>
      root.render(
        <ul>
          <IMessageConnector view={baseView} />
        </ul>,
      ),
    );
    const buttons = [...host.querySelectorAll<HTMLButtonElement>("button.acpmux-session-info-link")];
    expect(buttons.length).toBe(3);
    expect(buttons.every((b) => !b.disabled)).toBe(true);
    await act(async () => {
      buttons[0]!.click();
      buttons[1]!.click();
      buttons[2]!.click();
    });
    expect(actions).toEqual(["automation", "skip_automation", "disconnect"]);

    await act(async () =>
      root.render(
        <ul>
          <IMessageConnector view={{ ...baseView, busy: true }} />
        </ul>,
      ),
    );
    const disabledButtons = [...host.querySelectorAll<HTMLButtonElement>("button.acpmux-session-info-link")];
    expect(disabledButtons.every((b) => b.disabled)).toBe(true);
    act(() => root.unmount());
  });
});
