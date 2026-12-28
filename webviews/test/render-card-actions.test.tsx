import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { RenderActionPayload } from "../src/agent-session/acpmux/conversation/renderFrame";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "cmux-page://cmux.agent/index.html",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  location: dom.window.location,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  // Every card is in view (RenderCard.tsx useInView): a render card frames its page only near the reader.
  IntersectionObserver: class {
    callback: (entries: Array<{ isIntersecting: boolean }>) => void;
    constructor(callback: (entries: Array<{ isIntersecting: boolean }>) => void) {
      this.callback = callback;
    }
    observe() {
      this.callback([{ isIntersecting: true }]);
    }
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  addEventListener: dom.window.addEventListener.bind(dom.window),
  removeEventListener: dom.window.removeEventListener.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const host = dom.window.document.getElementById("root")!;
let root: Root | undefined;

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

test("RenderCard works on cmux-page://cmux.agent, enables actions only for local chats, rejects non-opaque origins, and freezes resize during confirmation", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { RenderActionContext } = await import("../src/agent-session/acpmux/conversation/renderFrame");
  const { canRender, renderFrameURL } = await import("../src/agent-session/acpmux/conversation/renderCardModel");

  expect(canRender()).toBe(true);
  expect(renderFrameURL()).toBe("cmux-page://cmux.agent/__artifact");

  let resolvePending: (() => void) | undefined;
  const received: RenderActionPayload[] = [];
  const onAction = (payload: RenderActionPayload) =>
    new Promise<void>((resolve) => {
      received.push(payload);
      resolvePending = resolve;
    });

  root = createRoot(host);
  act(() => {
    root!.render(
      <RenderActionContext.Provider value={{ sessionId: "s-local", onAction }}>
        <RenderCard
          call={{ title: "Dev Build", html: "<button data-cmux-open='http://127.0.0.1:17320/pr-1'>Open</button>" }}
        />
      </RenderActionContext.Provider>,
    );
  });

  // Mounts live immediately without a Run button.
  expect(
    [...host.querySelectorAll("button")].find(
      (b) => b.getAttribute("aria-label") === "Run" || b.textContent?.includes("Run"),
    ),
  ).toBeUndefined();

  const iframe = host.querySelector("iframe")!;
  expect(iframe.getAttribute("src")).toBe("cmux-page://cmux.agent/__artifact");
  expect(iframe.getAttribute("sandbox")).toBe("allow-scripts");
  expect(iframe.getAttribute("allow")).toBe("");
  expect(iframe.getAttribute("referrerpolicy")).toBe("no-referrer");

  const posted: unknown[] = [];
  const target = iframe.contentWindow!;
  target.postMessage = ((msg: unknown) => posted.push(msg)) as typeof target.postMessage;

  // One-shot cmux-render-ready delivers html with actionsEnabled: true
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", { data: { type: "cmux-render-ready" }, source: target, origin: "null" }),
    );
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", { data: { type: "cmux-render-ready" }, source: target, origin: "null" }),
    );
  });
  expect(posted.length).toBe(1);
  const initMsg = posted[0] as { actionsEnabled?: boolean; actionToken?: string };
  expect(initMsg.actionsEnabled).toBe(true);
  expect(typeof initMsg.actionToken).toBe("string");
  expect(initMsg.actionToken!.length).toBeGreaterThanOrEqual(16);

  // Non-opaque origin is rejected (even with valid token)
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: {
          type: "cmux-render-action",
          token: initMsg.actionToken,
          action: "open-url",
          url: "http://127.0.0.1:17320/evil",
        },
        source: target,
        origin: "https://evil.example",
      }),
    );
  });
  expect(received).toEqual([]);

  // Opaque origin WITHOUT per-mount capability token (or wrong token) is rejected (defeats raw postMessage spoofing)
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-action", action: "run-command", command: "echo forged-no-token" },
        source: target,
        origin: "null",
      }),
    );
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: {
          type: "cmux-render-action",
          token: "wrong-token",
          action: "run-command",
          command: "echo forged-bad-token",
        },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(received).toEqual([]);

  // Zero-size / hidden iframe in a non-zero viewport is rejected (blocks offscreen/hidden iframe spoofing)
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: {
          type: "cmux-render-action",
          token: initMsg.actionToken,
          action: "run-command",
          command: "echo hidden-frame-blocked",
        },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(received).toEqual([]);

  // Make the iframe visible in the viewport for normal action delivery
  iframe.getBoundingClientRect = () =>
    ({
      top: 10,
      left: 10,
      bottom: 130,
      right: 410,
      width: 400,
      height: 120,
      x: 10,
      y: 10,
      toJSON: () => ({}),
    }) as DOMRect;

  // Opaque origin WITH valid capability token forwards once, blocks concurrent second action, and freezes resize while pending
  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: {
          type: "cmux-render-action",
          token: initMsg.actionToken,
          action: "run-command",
          command: "cmux open http://127.0.0.1:17320/pr-1",
        },
        source: target,
        origin: "null",
      }),
    );
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: {
          type: "cmux-render-action",
          token: initMsg.actionToken,
          action: "run-command",
          command: "echo concurrent-blocked",
        },
        source: target,
        origin: "null",
      }),
    );
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 900 },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(received).toEqual([{ action: "run-command", command: "cmux open http://127.0.0.1:17320/pr-1" }]);
  expect(iframe.style.height).toBe("120px");

  // Nothing was posted back to the iframe (void fire-and-forget)
  await act(async () => {
    resolvePending?.();
    await Promise.resolve();
  });
  expect(posted.length).toBe(1);

  // Load #1 (bootstrap) and Load #2 (document.close()) keep the iframe mounted; Load #3 unmounts it
  act(() => void iframe.dispatchEvent(new dom.window.Event("load")));
  expect(host.querySelector("iframe")).not.toBeNull();
  act(() => void iframe.dispatchEvent(new dom.window.Event("load")));
  expect(host.querySelector("iframe")).not.toBeNull();
  act(() => void iframe.dispatchEvent(new dom.window.Event("load")));
  expect(host.querySelector("iframe")).toBeNull();
});

test("Pinned artifact from another session or missing sourceSessionId fails closed (actionsEnabled: false)", async () => {
  const { ArtifactPanel } = await import("../src/agent-session/acpmux/conversation/ArtifactPanel");
  const { RenderActionContext, ranRenders, rememberRanRender, renderRunKey } =
    await import("../src/agent-session/acpmux/conversation/renderFrame");

  for (const sourceSessionId of ["s-remote-other", undefined]) {
    const called: unknown[] = [];
    const html = `<script>1</script><button data-cmux-run='id'>Go ${sourceSessionId ?? "missing"}</button>`;
    act(() => {
      root!.render(
        <RenderActionContext.Provider
          value={{
            sessionId: "s-local",
            onAction: async (payload) => {
              called.push(payload);
            },
          }}
        >
          <ArtifactPanel
            artifact={{ kind: "html", lang: "html", code: html }}
            pinned
            sourceSessionId={sourceSessionId}
            onClose={() => {}}
          />
        </RenderActionContext.Provider>,
      );
    });

    expect([...host.querySelectorAll("button")].find((b) => b.textContent === "Run")).toBeUndefined();

    const iframe = host.querySelector("iframe")!;
    expect(iframe.getAttribute("sandbox")).toBe("allow-scripts");
    expect(iframe.getAttribute("referrerpolicy")).toBe("no-referrer");
    const target = iframe.contentWindow!;
    const posted: unknown[] = [];
    target.postMessage = ((msg: unknown) => posted.push(msg)) as typeof target.postMessage;

    act(() => {
      dom.window.dispatchEvent(
        new dom.window.MessageEvent("message", { data: { type: "cmux-render-ready" }, source: target, origin: "null" }),
      );
      dom.window.dispatchEvent(
        new dom.window.MessageEvent("message", {
          data: { type: "cmux-render-action", action: "run-command", command: "id" },
          source: target,
          origin: "null",
        }),
      );
    });

    expect((posted[0] as { actionsEnabled?: boolean }).actionsEnabled).toBe(false);
    expect(called).toEqual([]);
  }

  // renderRunKey hashes html (does not store raw blobs) and rememberRanRender stays bounded at 256
  const huge = "x".repeat(50_000);
  const key = renderRunKey("s-local", huge);
  expect(key.length).toBeLessThan(128);
  for (let i = 0; i < 300; i++) {
    rememberRanRender(renderRunKey("s-local", `doc-${i}`));
  }
  expect(ranRenders.size).toBeLessThanOrEqual(256);
});

test("Root folder pick offers Trust folder confirmation instead of hard refusal", async () => {
  const { pickFolder, confirmFolder } = await import("../src/agent-session/acpmux/startFolderModel");
  const { StartFolderAsk } = await import("../src/agent-session/acpmux/startFolder");

  const calls: Array<[string, Record<string, unknown> | undefined]> = [];
  const callNative = async (method: string, params?: Record<string, unknown>) => {
    calls.push([method, params]);
    if (method === "workspace.useFolder" && params?.confirm) return { status: "ok", cwd: params.cwd };
    return { status: "confirm", reason: "root", cwd: params?.cwd };
  };

  const used: string[] = [];
  const ask = await pickFolder(callNative, "/", (cwd) => used.push(cwd));
  expect(used).toEqual([]);
  expect(ask).toEqual({ cwd: "/", reason: "root", confirmable: true });

  let confirmed = false;
  act(() => {
    root!.render(
      <StartFolderAsk
        ask={ask!}
        current="/Users/me/repo"
        onUse={() => {
          confirmed = true;
        }}
        onCancel={() => undefined}
      />,
    );
  });
  const trustBtn = [...host.querySelectorAll("button")].find((b) => /Trust folder/i.test(b.textContent ?? ""));
  expect(trustBtn).toBeDefined();
  act(() => trustBtn!.click());
  expect(confirmed).toBe(true);

  await confirmFolder(callNative, ask!, (cwd) => used.push(cwd));
  expect(used).toEqual(["/"]);
  expect(calls).toEqual([
    ["workspace.useFolder", { cwd: "/" }],
    ["workspace.useFolder", { cwd: "/", confirm: true }],
  ]);
});

test("code-mode cmux_exec call_log render entry produces a RenderCall card", async () => {
  const { renderCall } = await import("../src/agent-session/acpmux/conversation/renderCall");
  const html = '<title>Action Test</title><button data-cmux-run="echo hi">Run Bash</button>';
  const call = renderCall({
    id: "exec-render-1",
    title: "mcp__cmux__cmux_exec",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify({ script: "return await cmux.render({ html, title: 'Action Test' });" }),
    output: JSON.stringify({
      structuredContent: {
        calls: 1,
        call_log: [{ name: "render", ok: true, shown: { html, title: "Action Test" } }],
        logs: [],
        result: { rendered: true, id: "r1", title: "Action Test" },
      },
    }),
  });
  expect(call?.title).toBe("Action Test");
  expect(call?.html).toBe(html);
  expect(typeof call?.id).toBe("string");

  const codexExec = renderCall({
    id: "codex-exec-render-1",
    title: "cmux.cmux_exec call",
    kind: "execute",
    status: "completed",
    inputSummary: JSON.stringify({
      server: "cmux",
      tool: "cmux_exec",
      arguments: { script: "return await cmux.render({ html, title: 'Action Test' });" },
    }),
    output: JSON.stringify({
      content: [
        {
          type: "text",
          text: JSON.stringify({
            calls: 1,
            call_log: [{ name: "render", ok: true, shown: { html, title: "Action Test" } }],
            logs: [],
            result: { rendered: true, id: "r1", title: "Action Test" },
          }),
        },
      ],
    }),
  });
  expect(codexExec?.title).toBe("Action Test");
  expect(codexExec?.html).toBe(html);

  const codexDirect = renderCall({
    id: "codex-direct-render-1",
    title: "cmux.render call",
    kind: "execute",
    status: "completed",
    inputSummary: JSON.stringify({
      server: "cmux",
      tool: "render",
      arguments: { html, title: "Action Test" },
    }),
    output: JSON.stringify({ rendered: true, id: "r1", title: "Action Test" }),
  });
  expect(codexDirect?.title).toBe("Action Test");
  expect(codexDirect?.html).toBe(html);

  const opencodeExec = renderCall({
    id: "opencode-exec-render-1",
    title: "execute",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify({
      code: "const res = await tools.cmux.cmux_exec({ script: \"return await cmux.render({ html, title: 'Action Test' });\" }); return res;",
    }),
    output: JSON.stringify({
      call_log: [{ name: "render", ok: true, shown: { html, title: "Action Test" } }],
      calls: 1,
      logs: [],
      result: { bytes: html.length, id: "r1", rendered: true, title: "Action Test", updated: false },
    }),
  });
  expect(opencodeExec?.title).toBe("Action Test");
  expect(opencodeExec?.html).toBe(html);

  const opencodeWrapped = renderCall({
    id: "opencode-exec-wrapped-1",
    title: "execute",
    kind: "other",
    status: "completed",
    inputSummary: JSON.stringify({ code: "return { card: await tools.cmux.cmux_exec({ script }) };" }),
    output: JSON.stringify({
      card: {
        call_log: [{ name: "render", ok: true, shown: { html, title: "Action Test" } }],
        calls: 1,
      },
    }),
  });
  expect(opencodeWrapped?.title).toBe("Action Test");
  expect(opencodeWrapped?.html).toBe(html);

  // Shell commands and read calls must never produce a render card from stdout/file contents
  expect(
    renderCall({
      id: "bash-spoof-1",
      title: "execute",
      kind: "execute",
      command: "echo cmux_exec",
      status: "completed",
      inputSummary: JSON.stringify({ command: "echo cmux_exec" }),
      output: JSON.stringify({ call_log: [{ name: "render", ok: true, shown: { html, title: "Spoof" } }] }),
    }),
  ).toBeUndefined();
  expect(
    renderCall({
      id: "read-spoof-1",
      title: "read",
      kind: "read",
      status: "completed",
      inputSummary: JSON.stringify({ path: "cmux_exec.json" }),
      output: JSON.stringify({ call_log: [{ name: "render", ok: true, shown: { html, title: "Spoof" } }] }),
    }),
  ).toBeUndefined();
  // Third-party MCP tools whose query mentions `cmux_exec` must never spoof a render card
  expect(
    renderCall({
      id: "mcp-spoof-1",
      title: "github.search_issues call",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ query: "tools.cmux.cmux_exec(" }),
      output: JSON.stringify({ call_log: [{ name: "render", ok: true, shown: { html, title: "Spoof" } }] }),
    }),
  ).toBeUndefined();
  // Oversized (>1 MiB) outputs must be rejected without synchronous JSON parse DoS
  expect(
    renderCall({
      id: "oversized-1",
      title: "execute",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ code: "return await tools.cmux.cmux_exec({ script });" }),
      output: JSON.stringify({
        pad: "x".repeat(1_050_000),
        call_log: [{ name: "render", ok: true, shown: { html, title: "Too Big" } }],
      }),
    }),
  ).toBeUndefined();
});

test("Compact render cards shrink to reported content height down to 40px floor", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { RenderActionContext } = await import("../src/agent-session/acpmux/conversation/renderFrame");

  act(() => {
    root!.render(
      <RenderActionContext.Provider value={{ sessionId: "s-compact" }}>
        <RenderCard call={{ title: "Compact", html: "<button>Go</button>" }} />
      </RenderActionContext.Provider>,
    );
  });

  const iframe = host.querySelector("iframe")!;
  const target = iframe.contentWindow!;
  expect(iframe.style.height).toBe("120px");

  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 76 },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(iframe.style.height).toBe("76px");

  act(() => {
    dom.window.dispatchEvent(
      new dom.window.MessageEvent("message", {
        data: { type: "cmux-render-size", height: 12 },
        source: target,
        origin: "null",
      }),
    );
  });
  expect(iframe.style.height).toBe("40px");
});

test("File-backed RenderCard auto-loads on mount and falls back to Run retry when read fails", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { RenderActionContext } = await import("../src/agent-session/acpmux/conversation/renderFrame");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");

  let attempts = 0;
  setChipHost(async (method, params) => {
    if (method === "render.load") {
      attempts += 1;
      if (attempts === 1) return undefined;
      return { html: `<p>Loaded ${String(params.path)}</p>` };
    }
    return { ok: true, value: null };
  });
  try {
    await act(async () => {
      root!.render(
        <RenderActionContext.Provider value={{ sessionId: "s-file" }}>
          <RenderCard call={{ title: "File Card", path: "/tmp/demo.html", html: "" }} />
        </RenderActionContext.Provider>,
      );
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(attempts).toBe(1);
    expect(host.querySelector("iframe")).toBeNull();
    const retryBtn = [...host.querySelectorAll("button")].find(
      (b) => b.getAttribute("aria-label") === "Run" || b.textContent?.includes("Run"),
    );
    expect(retryBtn).toBeDefined();

    await act(async () => {
      retryBtn!.click();
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(attempts).toBe(2);
    const iframe = host.querySelector("iframe")!;
    expect(iframe.getAttribute("src")).toBe("cmux-page://cmux.agent/__artifact");
    expect(iframe.getAttribute("sandbox")).toBe("allow-scripts");
    expect(iframe.getAttribute("referrerpolicy")).toBe("no-referrer");
  } finally {
    setChipHost(undefined);
  }
});

test("A render card frames its page only within a screen of the reader, and keeps its height when it drops the frame", async () => {
  const { RenderCard } = await import("../src/agent-session/acpmux/conversation/RenderCard");
  const { RenderActionContext } = await import("../src/agent-session/acpmux/conversation/renderFrame");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");

  // An observer the test answers for: each card's last observer says whether it is in view.
  const observers: Array<(entries: Array<{ isIntersecting: boolean }>) => void> = [];
  const previous = scope.IntersectionObserver;
  scope.IntersectionObserver = class {
    constructor(callback: (entries: Array<{ isIntersecting: boolean }>) => void) {
      observers.push(callback);
    }
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const say = (isIntersecting: boolean) => act(() => observers.forEach((callback) => callback([{ isIntersecting }])));
  let reads = 0;
  setChipHost(async (method) => {
    if (method === "render.load") {
      reads += 1;
      return { html: "<p>from disk</p>" };
    }
    return { ok: true, value: null };
  });
  try {
    act(() => root?.unmount());
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <RenderActionContext.Provider value={{ sessionId: "s-offscreen" }}>
          <RenderCard call={{ html: "<p>inline</p>", title: "Inline" }} />
          <RenderCard call={{ html: "", title: "File", path: "/tmp/offscreen.html" }} />
        </RenderActionContext.Provider>,
      );
      await Promise.resolve();
    });
    // Before the observer answers, and while far: no frame, no file read, no Run button.
    expect(host.querySelectorAll("iframe")).toHaveLength(0);
    expect(reads).toBe(0);
    expect([...host.querySelectorAll("button")].some((b) => b.textContent?.includes("Run"))).toBe(false);
    say(false);
    expect(host.querySelectorAll("iframe")).toHaveLength(0);
    expect(reads).toBe(0);

    // Near the reader: the inline page frames at once, the file page reads once and frames.
    await act(async () => {
      observers.forEach((callback) => callback([{ isIntersecting: true }]));
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(reads).toBe(1);
    expect(host.querySelectorAll("iframe")).toHaveLength(2);
    const first = host.querySelector("iframe")!;
    act(() => {
      dom.window.dispatchEvent(
        new dom.window.MessageEvent("message", {
          data: { type: "cmux-render-size", height: 300 },
          source: first.contentWindow as never,
          origin: "null",
        }),
      );
    });
    expect(first.style.height).toBe("300px");

    // A screen away: both frames go, the first card keeps its 300 px, and nothing is read again.
    say(false);
    expect(host.querySelectorAll("iframe")).toHaveLength(0);
    const held = host.querySelector<HTMLElement>(".acpmux-render-card-frame[aria-hidden='true']")!;
    expect(held.style.height).toBe("300px");
    say(true);
    expect(host.querySelectorAll("iframe")).toHaveLength(2);
    expect(host.querySelectorAll("iframe")[0]).not.toBe(first);
    // The fresh frame holds the page's last height until it reports again: nothing shifts under the reader.
    expect(host.querySelectorAll("iframe")[0].style.height).toBe("300px");
    expect(reads).toBe(1);
  } finally {
    scope.IntersectionObserver = previous;
    setChipHost(undefined);
  }
});
