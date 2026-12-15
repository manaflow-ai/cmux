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
  IntersectionObserver: class {
    observe() {}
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
  expect(renderFrameURL()).toBe("cmux-page://cmux.render/__artifact");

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

  const runBtn = [...host.querySelectorAll("button")].find(
    (b) => b.getAttribute("aria-label") === "Run" || b.textContent?.includes("Run"),
  )!;
  act(() => runBtn.click());

  const iframe = host.querySelector("iframe")!;
  expect(iframe.getAttribute("src")).toBe("cmux-page://cmux.render/__artifact");
  expect(iframe.getAttribute("sandbox")).toBe("allow-scripts");
  expect(iframe.getAttribute("allow")).toBe("");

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

    const runBtn = [...host.querySelectorAll("button")].find((b) => b.textContent === "Run")!;
    act(() => runBtn.click());

    const iframe = host.querySelector("iframe")!;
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
  const { RenderActionContext, ranRenders } = await import("../src/agent-session/acpmux/conversation/renderFrame");

  ranRenders.clear();
  act(() => {
    root!.render(
      <RenderActionContext.Provider value={{ sessionId: "s-compact" }}>
        <RenderCard call={{ title: "Compact", html: "<button>Go</button>" }} />
      </RenderActionContext.Provider>,
    );
  });

  const runBtn = [...host.querySelectorAll("button")].find((b) => b.textContent?.includes("Run"))!;
  act(() => runBtn.click());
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

test("file-backed renders wait for Run and load the selected file instead of starting an empty frame", async () => {
  const { RenderInlineToolCall } = await import("../src/agent-session/acpmux/conversation/RenderInline");
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  const loads: unknown[] = [];
  setChipHost(async (method, params) => {
    loads.push([method, params]);
    return { html: "<p>File preview</p>" };
  });
  try {
    for (const path of ["/tmp/first.html", "/tmp/second.html", "/tmp/first.html"]) {
      const tool =
        path === "/tmp/first.html"
          ? { title: "mcp__cmux__render", inputSummary: JSON.stringify({ path }) }
          : {
              title: "mcp__cmux__cmux_exec",
              output: JSON.stringify({ call_log: [{ name: "render", ok: true, shown: { path } }] }),
            };
      const previous = loads.length;
      await act(async () => {
        root!.render(<RenderInlineToolCall tool={{ id: "file-preview", status: "completed", ...tool }} />);
      });
      expect(loads).toHaveLength(previous);
      expect(host.querySelector("iframe")).toBeNull();
      await act(async () => host.querySelector<HTMLButtonElement>('button[aria-label="Run"]')!.click());
      expect(loads.slice(previous)).toEqual([["render.load", { path }]]);
      expect(host.querySelector("iframe")?.getAttribute("src")).toBe("cmux-page://cmux.render/__artifact");
    }
  } finally {
    setChipHost(undefined);
  }
});

test("scripted render calls wait for Run even in the native Chromium pane", async () => {
  const { RenderInlineToolCall } = await import("../src/agent-session/acpmux/conversation/RenderInline");
  for (const html of ["<script>void 0</script>", '<button onclick="void 0">Test</button>']) {
    const tool = {
      id: "active",
      title: "mcp__cmux__render",
      status: "completed" as const,
      inputSummary: JSON.stringify({ html }),
    };
    act(() => root!.render(<RenderInlineToolCall tool={tool} />));
    expect(host.querySelector("iframe")).toBeNull();
    act(() => host.querySelector<HTMLButtonElement>('button[aria-label="Run"]')!.click());
    expect(host.querySelector(".acpmux-render-card iframe")).not.toBeNull();
  }
});

test("on cmux.agent a passive render drafts a reply and scrolls tall pages without an Expand button", async () => {
  const { RenderInlineToolCall } = await import("../src/agent-session/acpmux/conversation/RenderInline");
  const { RenderActionContext } = await import("../src/agent-session/acpmux/conversation/renderFrame");
  const { ArtifactContext } = await import("../src/agent-session/acpmux/conversation/artifactPreview");
  const html = "<title>Tall</title><button data-cmux-draft='Ship the thicker jaw'>Thicker</button>";
  const received: RenderActionPayload[] = [];
  const opened: unknown[] = [];
  act(() => {
    root!.render(
      <ArtifactContext.Provider value={(artifact) => opened.push(artifact)}>
        <RenderActionContext.Provider
          value={{ sessionId: "s-inline", onAction: async (payload) => void received.push(payload) }}
        >
          <RenderInlineToolCall
            tool={{
              id: "toolu_inline",
              title: "mcp__cmux__render",
              status: "completed",
              inputSummary: JSON.stringify({ html }),
            }}
          />
        </RenderActionContext.Provider>
      </ArtifactContext.Provider>,
    );
  });
  // No card and no Run: the frame is there from the first draw, on the out-of-process endpoint.
  expect(host.querySelector(".acpmux-render-card")).toBeNull();
  expect([...host.querySelectorAll("button")].some((b) => b.textContent?.includes("Run"))).toBe(false);
  const iframe = host.querySelector(".acpmux-render-inline iframe") as HTMLIFrameElement;
  expect(iframe.title).toBe("Tall");
  expect(iframe.getAttribute("src")).toBe("cmux-page://cmux.render/__artifact");
  expect(iframe.getAttribute("sandbox")).toBe("allow-scripts");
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
  const target = iframe.contentWindow!;
  const posted: { type: string; css: string; actionToken?: string; html?: string }[] = [];
  target.postMessage = ((msg: (typeof posted)[number]) => posted.push(msg)) as typeof target.postMessage;
  const send = (data: Record<string, unknown>) =>
    act(
      () =>
        void dom.window.dispatchEvent(new dom.window.MessageEvent("message", { data, source: target, origin: "null" })),
    );

  send({ type: "cmux-render-ready" });
  expect(posted[0]!.html).toContain("script-src 'none'");
  expect(posted[0]!.html).toContain("data-cmux-draft");
  const { applyAgentTheme } = await import("../src/agent-session/shared/theme");
  const { renderFrameCSS } = await import("../src/agent-session/acpmux/conversation/renderBase");
  for (const [isDark, accent] of [
    [true, "teal"],
    [true, "purple"],
    [false, "blue"],
  ] as const) {
    const previous = posted.length;
    await act(async () => applyAgentTheme({ isDark, accent } as never));
    expect(host.querySelector(".acpmux-render-inline iframe")).toBe(iframe);
    expect(renderFrameCSS()).toContain(`--cmux-accent:${accent}`);
    expect(posted.slice(previous)).toEqual([
      { type: "cmux-render-theme", css: `${renderFrameCSS()}:where(body){margin:2px 0 4px}` },
    ]);
    send({ type: "cmux-render-ready" });
    await act(async () => applyAgentTheme({ isDark, accent } as never));
    expect(posted).toHaveLength(previous + 1);
  }
  send({
    type: "cmux-render-action",
    token: posted[0]!.actionToken,
    action: "draft-reply",
    text: "Ship the thicker jaw",
  });
  expect(received).toEqual([{ action: "draft-reply", text: "Ship the thicker jaw" }]);
  // The frame's size is frozen while an action is pending; let it settle.
  await act(async () => {
    await Promise.resolve();
  });

  const viewport = iframe.closest(".cv-scroll-box") as HTMLElement;
  expect(viewport.tabIndex).toBe(-1);
  Object.defineProperties(viewport, {
    clientHeight: { value: 480 },
    scrollHeight: { get: () => Number.parseInt(iframe.style.height, 10) },
  });
  send({ type: "cmux-render-size", height: 3000 });
  expect(viewport.tabIndex).toBe(0);
  expect(iframe.style.height).toBe("3000px");
  expect(viewport.hasAttribute("data-more-below")).toBe(true);
  viewport.scrollTop = 2520;
  viewport.dispatchEvent(new dom.window.Event("scroll"));
  expect(viewport.hasAttribute("data-more-below")).toBe(false);
  send({ type: "cmux-render-size", height: 9000 });
  expect(iframe.style.height).toBe("6000px");
  expect(viewport.hasAttribute("data-more-below")).toBe(true);
  send({ type: "cmux-render-size", height: 300 });
  expect(viewport.tabIndex).toBe(-1);
  expect(host.textContent).not.toContain("Expand");
  act(() => host.querySelector<HTMLButtonElement>('button[aria-label="Open preview"]')!.click());
  expect(opened).toEqual([{ kind: "html", lang: "html", code: html }]);
});
