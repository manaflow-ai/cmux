// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { Checkpoint } from "../src/agent-session/acpmux/checkpoints/protocol";
import type { BackgroundTask } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasks";
import type { AcpmuxActivity, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { AccountRunParams, AccountRunResult } from "../src/pages/shared/signIn/accountSignIn";
import type { AccountSignInController } from "../src/pages/shared/signIn/useAccountSignIn";
import type { LinkBubbleState } from "../src/pages/markdown/overlays";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "HTMLInputElement",
  "Event",
  "KeyboardEvent",
  "MouseEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

type FakeTimer = {
  id: number;
  fn: () => void;
  delay: number;
  at: number;
  cleared: boolean;
};

function installDomEnv() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
  });
  const scope = globalThis as Record<string, unknown>;
  const saved: Array<[string, boolean, unknown]> = DOM_KEYS.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    HTMLInputElement: dom.window.HTMLInputElement,
    Event: dom.window.Event,
    KeyboardEvent: dom.window.KeyboardEvent,
    MouseEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: () => 0,
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return { dom, saved, container: dom.window.document.getElementById("root")! };
}

function installFakeClock(win: Window) {
  let now = 1_000_000;
  let nextId = 1;
  const timers = new Map<number, FakeTimer>();
  const origDateNow = Date.now;
  const origGlobalSet = globalThis.setTimeout;
  const origGlobalClear = globalThis.clearTimeout;
  const origWinSet = win.setTimeout;
  const origWinClear = win.clearTimeout;

  const fakeSet = ((fn: TimerHandler, delay?: number) => {
    const id = nextId++;
    const ms = Math.max(0, Number(delay ?? 0));
    timers.set(id, {
      id,
      fn: typeof fn === "function" ? (fn as () => void) : () => {},
      delay: ms,
      at: now + ms,
      cleared: false,
    });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as unknown as typeof setTimeout;

  const fakeClear = ((id?: ReturnType<typeof setTimeout> | number) => {
    if (typeof id === "number") {
      const entry = timers.get(id);
      if (entry) {
        entry.cleared = true;
        timers.delete(id);
      }
    }
  }) as typeof clearTimeout;

  Date.now = () => now;
  globalThis.setTimeout = fakeSet;
  globalThis.clearTimeout = fakeClear;
  win.setTimeout = fakeSet as unknown as typeof win.setTimeout;
  win.clearTimeout = fakeClear as unknown as typeof win.clearTimeout;

  const active = () => Array.from(timers.values()).filter((t) => !t.cleared);

  return {
    now: () => now,
    active,
    advance(ms: number) {
      const target = now + ms;
      while (true) {
        let next: FakeTimer | undefined;
        for (const t of timers.values()) {
          if (!t.cleared && t.at <= target && (!next || t.at < next.at || (t.at === next.at && t.id < next.id))) {
            next = t;
          }
        }
        if (!next) break;
        now = next.at;
        timers.delete(next.id);
        next.fn();
      }
      now = target;
    },
    jump(ms: number) {
      now += ms;
    },
    restore() {
      Date.now = origDateNow;
      globalThis.setTimeout = origGlobalSet;
      globalThis.clearTimeout = origGlobalClear;
      win.setTimeout = origWinSet;
      win.clearTimeout = origWinClear;
      timers.clear();
    },
  };
}

function trackVisibility(doc: Document) {
  let added = 0;
  let removed = 0;
  const origAdd = doc.addEventListener.bind(doc);
  const origRemove = doc.removeEventListener.bind(doc);
  doc.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") added += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof doc.addEventListener;
  doc.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
    if (type === "visibilitychange") removed += 1;
    return origRemove(type, listener, opts as EventListenerOptions);
  }) as typeof doc.removeEventListener;

  let hidden = false;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });

  return {
    setHidden(next: boolean) {
      hidden = next;
      if (next) doc.documentElement.setAttribute("data-cmux-page-hidden", "1");
      else doc.documentElement.removeAttribute("data-cmux-page-hidden");
      doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
    },
    counts: () => ({ added, removed, active: added - removed }),
    restore() {
      doc.addEventListener = origAdd;
      doc.removeEventListener = origRemove;
    },
  };
}

async function flushMicrotasks(count = 6) {
  for (let i = 0; i < count; i += 1) {
    await Promise.resolve();
  }
}

describe("Wave 4O parked-tab timer hibernation & immediate unsubscribe", () => {
  test(
    "FileSearch hibernates debounce while hidden, resumes remaining/overdue time, and unsubscribes on fire",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const { FileSearch } = await importWithDom(() => import("../src/agent-session/acpmux/FileSearch"));
        const queries: string[] = [];
        await act(async () => {
          root.render(
            <FileSearch
              search={async (q) => {
                queries.push(q);
                return { root: "/repo", results: [{ path: "src/a.ts", matches: [] }] };
              }}
              debounceMs={80}
              onPick={() => {}}
              onClose={() => {}}
            />,
          );
        });

        const input = container.querySelector<HTMLInputElement>("input[role=combobox]")!;
        const setVal = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;

        const debounceTimers = () => clock.active().filter((t) => t.delay > 0);
        await act(async () => {
          setVal.call(input, "src");
          input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
        });
        expect(debounceTimers()).toHaveLength(1);
        expect(debounceTimers()[0]!.delay).toBe(80);
        expect(vis.counts().active).toBe(1);

        // Hide mid-debounce -> timer cancelled, 0 wakeups while parked
        clock.advance(30);
        expect(queries).toEqual([]);
        vis.setHidden(true);
        expect(debounceTimers()).toHaveLength(0);
        clock.advance(200);
        expect(queries).toEqual([]);

        // Restore after deadline -> fires immediately and unsubscribes debounce visibility listener
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(queries).toEqual(["src"]);
        expect(debounceTimers()).toHaveLength(0);
        // Subsequent hide/show cycle must not re-arm or re-query
        vis.setHidden(true);
        vis.setHidden(false);
        expect(debounceTimers()).toHaveLength(0);
        expect(queries).toEqual(["src"]);

        // Type again, hide at 20ms, restore at 50ms -> re-arms exact remaining 30ms
        await act(async () => {
          setVal.call(input, "src/a");
          input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
        });
        expect(debounceTimers()).toHaveLength(1);
        expect(debounceTimers()[0]!.delay).toBe(80);
        clock.advance(20);
        vis.setHidden(true);
        expect(debounceTimers()).toHaveLength(0);
        clock.jump(30);
        vis.setHidden(false);
        expect(debounceTimers()).toHaveLength(1);
        expect(debounceTimers()[0]!.delay).toBe(30);
        await act(async () => {
          clock.advance(30);
          await flushMicrotasks();
        });
        expect(queries).toEqual(["src", "src/a"]);
        expect(debounceTimers()).toHaveLength(0);
      } finally {
        await act(async () => root.unmount());
        expect(vis.counts().active).toBe(0);
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "CheckpointReview hibernates copy-feedback timer and unsubscribes immediately on completion",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const [{ CheckpointReview }, { checkpointStrings }, { COPIED_MS }] = await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/checkpoints/Review"),
            import("../src/agent-session/acpmux/checkpoints/strings"),
            import("../src/agent-session/acpmux/conversation/copyButtonModel"),
          ]),
        );
        const record: Checkpoint = {
          checkpoint_id: "cp-1",
          repository_id: "repo-1",
          worktree_id: "wt-1",
          ref: "refs/cmux/checkpoints/cp-1",
          object_id: "obj-1",
          revision: "rev-1",
          complete: true,
          created_at: "2026-12-29T00:00:00Z",
          expires_at: null,
          base: { head: "abcdef1234567890", branch: "main", detached: false },
          coverage: { included: 2, omitted: 0, unavailable: 0 },
          included: { tracked: 2, untracked: 0, staged_entries: 0 },
          bytes: { logical: 1024, newly_stored: 512 },
          limits: { max_bytes: 1_000_000, max_files: 1000, max_untracked_file_bytes: 100_000 },
          skipped_total: 0,
          skipped: [],
          pins: [],
        };
        await act(async () => {
          root.render(
            <CheckpointReview
              record={record}
              strings={checkpointStrings((k) => k)}
              onCreate={() => {}}
              onRefresh={() => {}}
              onCopy={async () => {}}
              onKeep={() => {}}
              onRelease={() => {}}
              onCancel={() => {}}
            />,
          );
        });

        const btn = container.querySelector<HTMLButtonElement>("button[data-copy-state]")!;
        await act(async () => {
          btn.click();
          await flushMicrotasks();
        });
        expect(btn.dataset.copyState).toBe("copied");
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(COPIED_MS);
        expect(vis.counts().active).toBe(1);

        // Hide -> cancels timer
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(COPIED_MS + 100);

        // Show after deadline -> clears copied state and unsubscribes immediately before unmount
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(btn.dataset.copyState).toBe("ready");
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "HarnessStatusCard hibernates copy-feedback timers and unsubscribes on completion",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        Object.defineProperty(dom.window.navigator, "clipboard", {
          configurable: true,
          value: { writeText: async () => {} },
        });
        const { HarnessStatusCard } = await importWithDom(
          () => import("../src/agent-session/acpmux/HarnessStatusCard"),
        );
        const summary: NonNullable<AcpmuxSnapshot["summary"]> = {
          sessionId: "s-1",
          cwd: "/repo",
          host: "mac",
          model: "claude",
          effort: "high",
          settingsSources: ["user", " ", "project"],
        };
        await act(async () => {
          root.render(<HarnessStatusCard summary={summary} onDismiss={() => {}} />);
        });
        expect(container.textContent).toContain("user, project");

        const copyAllBtn = container.querySelector<HTMLButtonElement>(".acpmux-harness-status__copy-all")!;
        await act(async () => {
          copyAllBtn.click();
          await flushMicrotasks();
        });
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(1200);
        expect(vis.counts().active).toBe(1);

        // Hide at 400ms, show at 700ms -> re-arms exact 500ms
        clock.advance(400);
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(300);
        vis.setHidden(false);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(500);

        await act(async () => {
          clock.advance(500);
          await flushMicrotasks();
        });
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "BackgroundTaskOutputView hibernates copy timer and unsubscribes on completion",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        Object.defineProperty(dom.window.navigator, "clipboard", {
          configurable: true,
          value: { writeText: async () => {} },
        });
        const [{ BackgroundTaskOutputView }, { COPIED_MS }] = await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/backgroundTasks/BackgroundTaskOutputView"),
            import("../src/agent-session/acpmux/conversation/copyButtonModel"),
          ]),
        );
        const task: BackgroundTask = {
          id: "t-1",
          kind: "command",
          title: "Build",
          command: "bun test",
          state: "running",
        };
        await act(async () => {
          root.render(<BackgroundTaskOutputView task={task} readsOutput={false} />);
        });

        const btn = container.querySelector<HTMLButtonElement>(".acpmux-bg-output__copy")!;
        await act(async () => {
          btn.click();
          await flushMicrotasks();
        });
        expect(btn.dataset.copied).toBe("true");
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(COPIED_MS);
        expect(vis.counts().active).toBe(1);

        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(COPIED_MS);
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(btn.dataset.copied).toBeUndefined();
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "LinkBubbleView hibernates copy feedback timer while hidden and unsubscribes on completion",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const [{ LinkBubbleView }, { UiProvider }] = await importWithDom(() =>
          Promise.all([import("../src/pages/markdown/linkOverlays"), import("../src/ui/UiProvider")]),
        );
        let copiedCount = 0;
        const bubble: LinkBubbleState = {
          id: 1,
          mode: "view",
          inserting: false,
          text: "Docs",
          href: "https://example.com",
          anchor: { left: 10, top: 10, right: 50, bottom: 26 },
          info: { target: "example.com", detail: "External link", state: "ok" },
          label: (k) => k,
          copy: () => {
            copiedCount += 1;
          },
          open: () => {},
          edit: () => {},
          remove: () => {},
          apply: () => {},
          cancel: () => {},
          suggest: async () => [],
        };
        await act(async () => {
          root.render(
            <UiProvider container={container}>
              <LinkBubbleView bubble={bubble} />
            </UiProvider>,
          );
          await flushMicrotasks();
        });
        const copyBtn = container.querySelector<HTMLButtonElement>('button[aria-label="copy"]')!;
        await act(async () => {
          copyBtn.click();
        });
        expect(copiedCount).toBe(1);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(1200);
        expect(vis.counts().active).toBe(1);

        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(1200);
        await act(async () => {
          vis.setHidden(false);
        });
        expect(container.querySelector('button[aria-label="copy"]')).not.toBeNull();
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "watchLogin pauses polling while parked, catches up on restore, and removes listener on sign-in",
    async () => {
      const { dom, saved } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      try {
        const { watchLogin } = await importWithDom(() => import("../src/agent-session/acpmux/loginWatch"));
        let checks = 0;
        let signedInCount = 0;
        let signedInNow = false;
        const stop = watchLogin("opencode", {
          check: async (id) => {
            checks += 1;
            return {
              id,
              auth: signedInNow ? "signedIn" : "signedOut",
              verdict: signedInNow ? "ready" : "installed-signed-out",
            } as never;
          },
          signedIn: () => {
            signedInCount += 1;
          },
          pollMs: 3000,
          waitMs: 60_000,
        });

        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(3000);
        expect(vis.counts().active).toBe(1);

        // Hide before first poll -> 0 timers while parked even after 20s
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.advance(20_000);
        await flushMicrotasks();
        expect(checks).toBe(0);

        // Restore -> overdue poll fires immediately, finds signedOut, arms next 3000ms poll
        vis.setHidden(false);
        await flushMicrotasks();
        expect(checks).toBe(1);
        expect(signedInCount).toBe(0);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(3000);

        // Next poll sees signedIn -> calls signedIn and removes visibility listener immediately
        signedInNow = true;
        clock.advance(3000);
        await flushMicrotasks();
        expect(checks).toBe(2);
        expect(signedInCount).toBe(1);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
        stop();
      } finally {
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useAccountSignIn hibernates SIGNED_IN_SHOWN_MS auto-dismiss while hidden and unsubscribes on dismiss",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        Object.defineProperty(dom.window.navigator, "clipboard", {
          configurable: true,
          value: { writeText: async () => {} },
        });
        const [{ useAccountSignIn, SIGNED_IN_SHOWN_MS }, { ACCOUNT_ACTIONS }] = await importWithDom(() =>
          Promise.all([
            import("../src/pages/shared/signIn/useAccountSignIn"),
            import("../src/pages/shared/signIn/accountSignIn"),
          ]),
        );
        let ctrl!: AccountSignInController;
        const transport = {
          run: async (params: AccountRunParams): Promise<AccountRunResult> => {
            if (params.action === ACCOUNT_ACTIONS.start) {
              return {
                ok: true,
                value: {
                  signIn: {
                    loginId: "login-1",
                    account: "acct-1",
                    url: "https://claude.ai/oauth/authorize",
                    userCode: "ABCD-1234",
                  },
                },
              } as unknown as AccountRunResult;
            }
            if (params.action === ACCOUNT_ACTIONS.finish) {
              return {
                ok: true,
                value: { finished: { signedIn: true, account: "alice@example.com" } },
              } as unknown as AccountRunResult;
            }
            return { ok: true, value: {} } as AccountRunResult;
          },
        };
        function Harness() {
          ctrl = useAccountSignIn(transport);
          return <div data-state={ctrl.running?.view.state ?? "idle"} />;
        }
        await act(async () => {
          root.render(<Harness />);
        });
        await act(async () => {
          ctrl.start("claude", null);
          await flushMicrotasks(12);
        });
        expect(ctrl.running?.view.state).toBe("signedIn");
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(SIGNED_IN_SHOWN_MS);
        expect(vis.counts().active).toBe(1);

        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(SIGNED_IN_SHOWN_MS + 50);

        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(ctrl.running).toBeNull();
        expect(vis.counts().active).toBe(0);
      } finally {
        await act(async () => root.unmount());
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Wave 4O hot-path allocation & algorithmic cuts", () => {
  test("textCodec single-pass analyzeText, large LineEndings.apply, and zero-alloc lineEndingLabel", async () => {
    const { analyzeText, LineEndings, lineEndingLabel, BOM } = await import("../src/pages/editor/textCodec");

    const uniformLf = analyzeText(`${BOM}a\nb\nc\n`);
    expect(uniformLf).toEqual({ bom: true, eol: "\n", endings: null, body: "a\nb\nc\n" });
    expect(lineEndingLabel(uniformLf)).toBe("LF");

    const uniformCrlf = analyzeText("a\r\nb\r\n");
    expect(uniformCrlf).toEqual({ bom: false, eol: "\r\n", endings: null, body: "a\r\nb\r\n" });
    expect(lineEndingLabel(uniformCrlf)).toBe("CRLF");

    const loneCr = analyzeText("a\rb\r");
    expect(loneCr).toEqual({ bom: false, eol: "\r", endings: ["\r", "\r"], body: "a\rb\r" });
    expect(lineEndingLabel(loneCr)).toBe("CR");

    const mixed = analyzeText("a\nb\r\nc\rd");
    expect(mixed.endings).toEqual(["\n", "\r\n", "\r"]);
    expect(mixed.eol).toBe("\n");
    expect(lineEndingLabel(mixed)).toBe("mixed");

    // Large paste (> 1024 breaks) followed by another edit in the same apply() call
    const tracked = new LineEndings(mixed);
    const bigPaste = "x\n".repeat(1200);
    tracked.apply([
      { startLineNumber: 2, endLineNumber: 3, text: bigPaste },
      { startLineNumber: 1, endLineNumber: 2, text: "y\nz" },
    ]);
    const lines = Array.from({ length: 1203 }, () => "L");
    const encoded = tracked.encode(lines);
    expect(encoded.startsWith("L\nL\n")).toBe(true);
    expect(encoded.endsWith("L\rL")).toBe(true);
  });

  test("toolPaths zero-alloc firstWord, fromFolder, patchPaths, titlePath, and shared EMPTY_MCP_NAMES", async () => {
    const { editedPaths, toolLabel } = await import("../src/agent-session/acpmux/toolPaths");
    const patchTool = {
      id: "t1",
      title: "apply_patch",
      inputSummary: JSON.stringify({
        patch: "*** Begin Patch\n*** Update File: src/a.ts\n*** Move to: src/b.ts\n*** Add File: src/c.ts\n",
      }),
    } as NonNullable<AcpmuxActivity["tool"]>;
    expect(editedPaths(patchTool)).toEqual(["src/a.ts", "src/c.ts", "src/b.ts"]);

    const multiSpaceTitle = {
      id: "t2",
      title: "  Edit   `src/foo  bar.ts`  ",
    } as NonNullable<AcpmuxActivity["tool"]>;
    expect(editedPaths(multiSpaceTitle)).toEqual(["src/foo bar.ts"]);

    const readTool = {
      id: "t3",
      title: "read_file",
      inputSummary: JSON.stringify({ file_path: "/repo/dir/sub/file.ts" }),
    } as NonNullable<AcpmuxActivity["tool"]>;
    expect(toolLabel(readTool, "Read", (c) => c, "/repo/dir///")).toBe("Read sub/file.ts");
  });

  test("incomingMessageCardModel zero-alloc modelMark, senderAbout, and senderLabel", async () => {
    const { modelMark, senderAbout, senderLabel } =
      await import("../src/agent-session/acpmux/conversation/incomingMessageCardModel");
    expect(modelMark("openrouter/anthropic/opus-4:thinking")).toBe("claude");
    expect(modelMark("openai/gpt-5///")).toBe("openai");
    expect(modelMark("   ")).toBeUndefined();
    expect(senderAbout("codex", { model: "gpt-5", effort: "high" }, {})).toContain("·");
    expect(senderAbout(undefined, undefined, {})).toBeUndefined();
    expect(senderLabel("Host-Box-01/merge-timeout", "host-box-01")).toBe("merge-timeout");
    expect(senderLabel("other/chat", "host-box-01")).toBe("other/chat");
  });

  test("nativeSessionInfoModel orderSections preserves order and filters hidden via Set", async () => {
    const { orderSections } = await import("../src/agent-session/acpmux/session-info/native/nativeSessionInfoModel");
    const { sectionOrder } = await import("../src/agent-session/acpmux/session-info/sectionOrder");
    const ids = sectionOrder();
    const sections = ids.map((id) => ({
      id,
      title: `Title ${id}`,
      group: "about" as const,
      open: true,
      foldable: true,
      rows: [],
    }));
    const ordered = orderSections([undefined, ...sections.slice().reverse()], (k) => k, [ids[0]!]);
    expect(ordered.map((s) => s.id)).toEqual(ids.slice(1));
    expect(ordered.every((s) => s.reorderable && s.reorderLabel === "sessionInfo.reorderSection")).toBe(true);
  });

  test(
    "TurnWaterfall lanes O(N) grouping and AgentCallCard firstWords streaming line scan",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const root = createRoot(container);
      try {
        const [{ TurnWaterfall }, { AgentCallCard }] = await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/conversation/TurnWaterfall"),
            import("../src/agent-session/acpmux/conversation/AgentCallCard"),
          ]),
        );
        const work: AcpmuxActivity[] = [
          {
            kind: "tool",
            text: "bash",
            tool: {
              id: "c1",
              title: "bash",
              kind: "execute",
              status: "completed",
              command: "ls",
              startedAt: 1000,
              endedAt: 2000,
            },
          },
          {
            kind: "tool",
            text: "bash",
            tool: {
              id: "c2",
              title: "bash",
              kind: "execute",
              status: "completed",
              command: "pwd",
              startedAt: 2000,
              endedAt: 3500,
            },
          },
          {
            kind: "tool",
            text: "read",
            tool: {
              id: "c3",
              title: "Read a.ts",
              kind: "read",
              status: "completed",
              inputSummary: '{"file_path":"a.ts"}',
              startedAt: 3500,
              endedAt: 4500,
            },
          },
        ];
        await act(async () => {
          root.render(
            <TurnWaterfall
              row={{ at: 1000, durationMs: 3500, workEndedAt: 4500 }}
              work={work}
              look="lanes"
              form="chart"
            />,
          );
        });
        const laneItems = container.querySelectorAll(".cv-waterfall__lane");
        expect(laneItems.length).toBe(2);
        expect(laneItems[0]!.querySelectorAll(".cv-waterfall__bar").length).toBe(2);
        expect(laneItems[1]!.querySelectorAll(".cv-waterfall__bar").length).toBe(1);

        // AgentCallCard preview scans line-by-line and strips Markdown heading prefix
        const bigReport = "\n\n### First real line\n" + "line\n".repeat(5000);
        await act(async () => {
          root.render(
            <AgentCallCard
              look="preview"
              call={{
                description: "Check repo",
                prompt: "Explore the repository",
                type: "Explore",
                running: false,
                failed: false,
                durationMs: 4200,
                toolUses: 3,
                tokens: 1500,
                report: bigReport,
              }}
              tool={{ id: "ag-1", title: "Agent", status: "completed", startedAt: 0, endedAt: 4200 }}
            />,
          );
        });
        expect(container.textContent).toContain("First real line");
        expect(container.querySelector(".cv-agentcall__status-text")?.textContent).toBe(
          "Done · 4s · 3 tool uses · 1.5k tokens",
        );
      } finally {
        await act(async () => root.unmount());
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
