// l10n-allow-file: test fixtures and assertions, not shipped UI.
import { describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { NeedsYouItem } from "../src/agent-session/acpmux/needsYou/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { RowToolBinding } from "../src/agent-session/acpmux/header/nativeRowTools";
import type { PageClient, PageHandler } from "../src/pages/shared/pageClient";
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
  "__cmuxStrings",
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
  let now = 2_000_000;
  let nextId = 1;
  const timers = new Map<number, FakeTimer>();
  const origDateNow = Date.now;
  const origPerfNow = globalThis.performance?.now?.bind(globalThis.performance);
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
  if (globalThis.performance) {
    globalThis.performance.now = () => now;
  }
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
      if (globalThis.performance && origPerfNow) {
        globalThis.performance.now = origPerfNow;
      }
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
    return origRemove(type, listener, opts as AddEventListenerOptions);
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

async function flushMicrotasks(count = 8) {
  for (let i = 0; i < count; i += 1) {
    await Promise.resolve();
  }
}

describe("Wave 4P parked-tab timer hibernation & immediate unsubscribe", () => {
  test(
    "ErrorDetails hibernates COPIED_MS timer while hidden and unsubscribes on completion",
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
        const [{ ErrorDetails }, { COPIED_MS }] = await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/conversation/ErrorDetails"),
            import("../src/agent-session/acpmux/conversation/copyButtonModel"),
          ]),
        );
        await act(async () => {
          root.render(<ErrorDetails text="boom stack" />);
        });
        const btn = container.querySelector<HTMLButtonElement>("button.cv-turn-auth-action")!;
        await act(async () => {
          btn.click();
          await flushMicrotasks();
        });
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(COPIED_MS);
        expect(vis.counts().active).toBe(1);

        // Hide mid-timer -> cancels timer; restore after 400ms -> re-arms exact remaining delay
        clock.advance(200);
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(400);
        vis.setHidden(false);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(COPIED_MS - 600);

        await act(async () => {
          clock.advance(COPIED_MS - 600);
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
    "useStopPresence hibernates dwell/linger timer while parked and unsubscribes on wake",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const { useStopPresence, DWELL_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/composer/turnPresence"),
        );
        let latest = { shown: false, lingering: false, pulses: 0 };
        function Probe({ running }: { running: boolean }) {
          latest = useStopPresence(running, "chat-1");
          return <div data-shown={String(latest.shown)} />;
        }
        await act(async () => {
          root.render(<Probe running={false} />);
        });
        expect(latest.shown).toBe(false);
        expect(clock.active()).toHaveLength(0);

        // Start running -> dwell timer armed for DWELL_MS
        await act(async () => {
          root.render(<Probe running={true} />);
        });
        expect(latest.shown).toBe(false);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(DWELL_MS);
        expect(vis.counts().active).toBe(1);

        // Hide while waiting out dwell -> 0 timers while parked
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(DWELL_MS + 50);

        // Restore -> fires immediately, shows Stop, and drops visibility listener before unmount
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(latest.shown).toBe(true);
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
    "useBackgroundTaskOutput hibernates prefetch and reread timers while hidden and unsubscribes on fire",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const {
          BackgroundTaskOutputContext,
          useBackgroundTaskOutput,
          BACKGROUND_PREFETCH_DELAY_MS,
          BACKGROUND_REREAD_MS,
        } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/backgroundTaskOutput"));
        let reads = 0;
        let running = true;
        const reader = {
          sessionId: "sess-bg",
          source: {
            listProcesses: async () => {
              reads += 1;
              return { processes: [{ id: "p-1", toolCallId: "tc-1", state: running ? "running" : "exited" }] };
            },
            tailProcess: async () => ({ data: btoa("hello\n"), fromByte: 0 }),
          },
        };
        function Probe() {
          const read = useBackgroundTaskOutput("tc-1", true);
          return <div data-settled={String(read.settled)} />;
        }
        await act(async () => {
          root.render(
            <BackgroundTaskOutputContext.Provider value={reader}>
              <Probe />
            </BackgroundTaskOutputContext.Provider>,
          );
        });
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(BACKGROUND_PREFETCH_DELAY_MS);
        expect(vis.counts().active).toBe(1);

        // Hide -> cancels prefetch timer
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.jump(BACKGROUND_PREFETCH_DELAY_MS + 10);
        expect(reads).toBe(0);

        // Restore -> fires overdue prefetch -> task still running -> arms reread backoff timer
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(reads).toBe(1);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(BACKGROUND_REREAD_MS);

        // Hide during reread backoff, mark exited, restore past deadline -> settles and removes listener
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        running = false;
        clock.jump(BACKGROUND_REREAD_MS + 10);
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(reads).toBe(2);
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
    "IssuesStore hibernates periodic refresh timer while hidden and catches up on visibility restore",
    async () => {
      const { dom, saved } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      try {
        const [{ IssuesStore }, { REFRESH_MS }] = await importWithDom(() =>
          Promise.all([import("../src/pages/github/issuesStore"), import("../src/pages/github/store")]),
        );
        let calls = 0;
        const client: PageClient = {
          async call<R>() {
            calls += 1;
            return { issues: [] } as R;
          },
          async subscribe() {
            return () => {};
          },
          handle(_op: string, _handler: PageHandler) {
            return () => {};
          },
        };
        const store = new IssuesStore(client, () => {});
        await store.route("#/issues?repo=acme/app");
        expect(calls).toBe(1);
        expect(clock.active()).toHaveLength(1);
        expect(clock.active()[0]!.delay).toBe(REFRESH_MS);
        expect(vis.counts().active).toBe(1);

        // Hide -> cancels refresh timer; advancing past REFRESH_MS while hidden does 0 calls
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.advance(REFRESH_MS + 5000);
        await flushMicrotasks();
        expect(calls).toBe(1);

        // Restore -> catches up immediately and arms next REFRESH_MS
        vis.setHidden(false);
        await flushMicrotasks();
        expect(calls).toBe(2);
        expect(clock.active()).toHaveLength(1);

        // stop() clears timer and visibility listener cleanly
        store.stop();
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
      } finally {
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "BillingStore hibernates failure retry timer while parked and cleans up listener on success/stop",
    async () => {
      const { dom, saved } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      try {
        const { BillingStore } = await importWithDom(() => import("../src/pages/chief-usage/billing"));
        let calls = 0;
        let fail = true;
        const client: PageClient = {
          async call<R>() {
            calls += 1;
            if (fail) throw new Error("network down");
            return { plan: "pro", meters: [] } as R;
          },
          async subscribe() {
            return () => {};
          },
          handle(_op: string, _handler: PageHandler) {
            return () => {};
          },
        };
        const store = new BillingStore(client, () => clock.now());
        await store.load();
        expect(calls).toBe(1);
        expect(clock.active()).toHaveLength(1);
        expect(vis.counts().active).toBe(1);

        // Hide while waiting for retry -> 0 timers while parked
        vis.setHidden(true);
        expect(clock.active()).toHaveLength(0);
        clock.advance(60_000);
        await flushMicrotasks();
        expect(calls).toBe(1);

        // Restore after deadline with network recovered -> retries immediately and drops listener
        fail = false;
        vis.setHidden(false);
        await flushMicrotasks();
        expect(calls).toBe(2);
        expect(clock.active()).toHaveLength(0);
        expect(vis.counts().active).toBe(0);
        store.stop();
      } finally {
        clock.restore();
        vis.restore();
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "AgentToolsCard hibernates copy-command feedback timer while hidden and unsubscribes on fire",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const vis = trackVisibility(dom.window.document);
      const clock = installFakeClock(dom.window as unknown as Window);
      const root = createRoot(container);
      try {
        const [{ AgentToolsCard }, { SettingsContext }] = await importWithDom(() =>
          Promise.all([
            import("../src/pages/settings/components/AgentToolsCard"),
            import("../src/pages/settings/context"),
          ]),
        );
        const copied: string[] = [];
        const memory = new Map<string, unknown>();
        const fakeStore = {
          cardAccount: () => "local",
          recallCard: (k: string) => memory.get(k) ?? null,
          rememberCard: (k: string, _account: string, v: unknown) => {
            memory.set(k, v);
          },
          runAgentTools: async () => ({
            loaded: true,
            choice: "on",
            applying: false,
            rows: [{ id: "claude", name: "Claude Code", state: "terminals" }],
            manual: ["claude --mcp-config /tmp/cmux.json", "custom-tool --flag"],
          }),
          copy: async (line: string) => {
            copied.push(line);
          },
        };
        await act(async () => {
          root.render(
            <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
              <AgentToolsCard />
            </SettingsContext.Provider>,
          );
          await flushMicrotasks();
        });
        expect(container.textContent).toContain("custom-tool");
        const copyBtn = container.querySelector<HTMLButtonElement>('[data-agent-tools-action="copy"]')!;
        await act(async () => {
          copyBtn.click();
        });
        expect(copied).toEqual(["claude --mcp-config /tmp/cmux.json"]);
        const copyTimers = () => clock.active().filter((t) => t.delay > 0);
        expect(copyTimers()).toHaveLength(1);
        expect(copyTimers()[0]!.delay).toBe(1800);

        vis.setHidden(true);
        expect(copyTimers()).toHaveLength(0);
        clock.jump(1800);
        await act(async () => {
          vis.setHidden(false);
          await flushMicrotasks();
        });
        expect(copyTimers()).toHaveLength(0);
        expect(copyBtn.textContent).not.toBe("Copied");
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
});

describe("Wave 4P hot-path O(N^2) & allocation cuts", () => {
  test("userBubbleModel recordedFiles and zero-alloc withoutFileNotes fast path", async () => {
    const { recordedFiles, withoutFileNotes } =
      await import("../src/agent-session/acpmux/conversation/userBubbleModel");
    const parts: NonNullable<AcpmuxRow["inlineParts"]> = [
      { kind: "text", text: "Hello world" },
      { kind: "file", uri: "file:///tmp/a.pdf", mimeType: "application/pdf", name: "a.pdf" },
      { kind: "file", uri: "file:///tmp/v.mp4", mimeType: "video/mp4", name: "v.mp4" },
      { kind: "file", uri: "file:///tmp/orig.png", mimeType: "image/png", name: "orig.png" },
    ];
    const files = recordedFiles(parts, new Set(["/tmp/orig.png"]));
    expect(files?.map((f) => f.path)).toEqual(["/tmp/a.pdf"]);
    expect(recordedFiles(undefined)).toBeUndefined();

    // Unchanged row returns the exact same object reference (zero array allocation)
    const cleanRow = { text: "plain prompt", inlineParts: parts };
    expect(withoutFileNotes(cleanRow)).toBe(cleanRow);
  });

  test("writtenArtifacts, nativeFoldedRows, and forumRules flatten without intermediate flatMap arrays", async () => {
    const [{ writtenArtifacts }, { nativeFoldedRows }, { forumRules }] = await Promise.all([
      import("../src/agent-session/acpmux/conversation/writtenArtifactsModel"),
      import("../src/agent-session/acpmux/header/nativeFoldedRows"),
      import("../src/agent-session/acpmux/rulesNoticeModel"),
    ]);

    expect(writtenArtifacts([{ id: "r1", kind: "agent", text: "", items: [] } as unknown as AcpmuxRow])).toEqual([]);

    const dispatched: Array<{ id: string; menuItemId?: string }> = [];
    const bindings: RowToolBinding[] = [
      {
        tool: {
          id: "needs-you",
          label: "Needs You",
          symbol: "bell",
          enabled: true,
          toggled: false,
          menu: [
            {
              id: "grp",
              label: "Chat A",
              enabled: true,
              children: [{ id: "allow", label: "Allow", enabled: true }],
            },
          ],
        },
        run: (menuItemId?: string) => {
          dispatched.push({ id: "needs-you", menuItemId });
        },
      },
      {
        tool: { id: "terminal", label: "Terminal", symbol: "terminal", enabled: true, toggled: false },
        run: () => {
          dispatched.push({ id: "terminal" });
        },
      },
    ];
    const folded = nativeFoldedRows(["chat-menu", "needs-you", "terminal", "missing"], () => bindings);
    const items = folded as Array<{ key?: string; children?: Array<{ key: string }> }>;
    expect(items.map((r) => r.key)).toEqual(["folded-needs-you", "folded-terminal"]);
    expect(items[0]!.children?.map((c) => c.key)).toEqual(["folded-needs-you-grp-header", "folded-needs-you-allow"]);

    const rules = forumRules({
      rules: [
        null,
        {
          id: "1",
          key: "k1",
          body: "Be concise",
          author: { kind: "person", account: "leo" },
          created: 100,
          acks: [{ sessionId: "s1", at: 101 }, { invalid: true }],
        },
      ],
    });
    expect(rules).toHaveLength(1);
    expect(rules[0]!.acks).toEqual([{ sessionId: "s1", at: 101 }]);
  });

  test(
    "HomeInbox grouped O(N) folder grouping and ThemeOverrides O(N) source grouping",
    async () => {
      const { dom, saved, container } = installDomEnv();
      const root = createRoot(container);
      try {
        const [{ HomeInbox }, { ThemeOverrides }, { SettingsContext }, { installCatalog }, catalog] =
          await importWithDom(() =>
            Promise.all([
              import("../src/agent-session/acpmux/HomeInbox"),
              import("../src/pages/settings/components/ThemeOverrides"),
              import("../src/pages/settings/context"),
              import("../src/pages/settings/strings"),
              import("../src/pages/settings/generated/strings.json"),
            ]),
          );
        installCatalog(catalog.default as never);
        const sessions: AcpmuxSessionEntry[] = [
          { sessionId: "s1", cwd: "/repo/alpha", title: "Alpha" } as unknown as AcpmuxSessionEntry,
          { sessionId: "s2", cwd: "/repo/beta", title: "Beta" } as unknown as AcpmuxSessionEntry,
        ];
        const items: NeedsYouItem[] = [
          {
            id: "i1",
            sessionId: "s1",
            kind: "approval",
            title: "Run tests",
            detail: "bun test",
            who: { name: "Alpha" },
            answers: [
              { id: "allow", tone: "allow", label: "Allow once" },
              { id: "deny", tone: "deny", label: "Deny" },
            ],
          } as unknown as NeedsYouItem,
          {
            id: "i2",
            sessionId: "s1",
            kind: "approval",
            title: "Run lint",
            who: { name: "Alpha" },
            answers: [{ id: "allow", tone: "allow", label: "Allow once" }],
          } as unknown as NeedsYouItem,
          {
            id: "i3",
            sessionId: "s2",
            kind: "input",
            title: "Pick mode",
            who: { name: "Beta" },
            answers: [],
          } as unknown as NeedsYouItem,
        ];
        await act(async () => {
          root.render(
            <HomeInbox
              items={items}
              sessions={sessions}
              look="grouped"
              actions={{ answer: async () => "answered", open: () => {} }}
            />,
          );
        });
        const groups = container.querySelectorAll(".acpmux-home-inbox-group");
        expect(groups.length).toBe(2);
        expect(groups[0]!.querySelectorAll(".acpmux-home-inbox-row").length).toBe(2);
        expect(groups[1]!.querySelectorAll(".acpmux-home-inbox-row").length).toBe(1);

        // ThemeOverrides O(N) sources & keyList deduplication
        const overrideState = {
          host: {
            theme_overrides: [
              { file: "~/.config/ghostty/config", line: 10, key: "background" },
              { file: "~/.config/ghostty/config", line: 2, key: "foreground" },
              { file: "~/.config/ghostty/config", line: 5, key: "background" },
            ],
          },
        };
        const fakeSettingsStore = {
          subscribe: () => () => {},
          getSnapshot: () => overrideState,
          releaseThemeOverrides: async () => ({ ok: true }),
          openThemeOverrides: () => {},
        };
        await act(async () => {
          root.render(
            <SettingsContext.Provider value={{ store: fakeSettingsStore as never, router: {} as never }}>
              <ThemeOverrides disabled={false} />
            </SettingsContext.Provider>,
          );
        });
        expect(container.textContent).toContain("2, 5, 10");
        expect(container.textContent).toContain("background");
        expect(container.textContent).toContain("foreground");
      } finally {
        await act(async () => root.unmount());
        await teardownDom(saved, { window: dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
