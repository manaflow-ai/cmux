// warmGalleryFrame's retries on a cold dev server, driven by a stand-in browser and dev server (no
// engine needed).
//
// #26637's warm-up on a cold fleet worker (2026-10-28): the dependency optimizer bundled again
// while the stage loaded and reloaded the page, the stage failed to mount on "Failed to fetch
// dynamically imported module", and the next goto on that page never committed, so one goto spent
// the whole 100 s budget. A fresh page, once the optimizer settled, loaded in about 1 s. A failed
// import with no optimizer reload (a missing module) must still fail at once.
import { expect, test } from "bun:test";
import { createServer as createHttpServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { ViteDevServer } from "vite";
import { SHARED_CONTROL, viteStandIn } from "./support/sharedServers";
import { claimPerfBudgetHits } from "./support/perfBudgetGate";
import { createSharedViteControlPlugin } from "./support/sharedServers.vite";
import {
  dynamicImportFailed,
  mountFailure,
  NAVIGATION_ATTEMPT_MS,
  outdatedOptimizeDep,
  stalled,
  warmGalleryFrame,
} from "./support/galleryFrame";

/** One page's load: a goto that fails, or the stage's ready flag and text; `bundle` starts an optimizer run. */
type Step = { goto?: Error; ready?: string; text?: string; bundle?: boolean };

/**
 * A dev server with only what warmGalleryFrame reads: its port, hot channel and optimizer. `bundle()`
 * starts an optimizer run as a page's load would: the dependency it discovers is processing until
 * the next macrotask, and only then does the optimizer send its full reload (late, as Vite does),
 * so a warm-up that did not wait for the optimizer would miss the reload. `idle` replaces the
 * request-idle wait (a promise that never settles models a stuck optimizer).
 */
function fakeServer({ idle }: { idle?: () => Promise<void> } = {}) {
  const discovered: Record<string, { processing?: Promise<void> }> = {};
  const client = {
    hot: { send(_payload: unknown) {} },
    waitForRequestsIdle: idle ?? (async () => {}),
    depsOptimizer: { metadata: { discovered } },
  };
  const server = { httpServer: { address: () => ({ port: 1 }) }, environments: { client } };
  let runs = 0;
  const bundle = () => {
    const dep = { processing: undefined as Promise<void> | undefined };
    dep.processing = new Promise<void>((resolve) =>
      setTimeout(() => {
        dep.processing = undefined;
        // The hot channel warmGalleryFrame counts (it wraps send on its first look).
        server.environments.client.hot.send({ type: "full-reload" });
        resolve();
      }, 0),
    );
    discovered[`dep${runs++}`] = dep;
  };
  return { server: server as unknown as ViteDevServer, bundle };
}

/** A browser whose Nth page plays steps[N] (then `rest`); `bundle` starts an optimizer run. */
function fakeBrowser(steps: Step[], rest: Step = { ready: "1" }, bundle: () => void = () => {}) {
  const pages: { closed: boolean; gotos: { url: string; timeout: number | undefined }[] }[] = [];
  const browser = {
    async newPage() {
      const step = steps[pages.length] ?? rest;
      const record = { closed: false, gotos: [] as { url: string; timeout: number | undefined }[] };
      pages.push(record);
      return {
        on() {},
        async goto(url: string, options?: { timeout?: number }) {
          record.gotos.push({ url, timeout: options?.timeout });
          if (step.bundle) bundle();
          if (step.goto) throw step.goto;
        },
        async waitForFunction() {},
        async evaluate() {
          return [step.ready ?? "1", step.text ?? ""];
        },
        async close() {
          record.closed = true;
        },
      };
    },
  };
  return { browser: browser as never, pages };
}

function timeout(ms: number): Error {
  const error = new Error(
    `page.goto: Timeout ${ms}ms exceeded.\nCall log:\n  - navigating to "http://127.0.0.1:1/gallery/frame.html"`,
  );
  error.name = "TimeoutError";
  return error;
}

const STALE_IMPORT =
  "agent-pane.chat-width#default failed to mount:\nTypeError: Failed to fetch dynamically imported module: http://127.0.0.1:35565/gallery/src/agent-session/acpmux/main.tsx";
const MISSING_MODULE =
  "agent-pane.chat-width#default failed to mount:\nTypeError: Failed to fetch dynamically imported module: http://127.0.0.1:35565/gallery/src/agent-session/acpmux/Gone.tsx";
const OUTDATED =
  'agent-pane.chat-width#default failed to mount:\nError: 504 (Outdated Optimize Dep) for "/gallery/node_modules/.vite/deps/react.js"';

test("an import that failed while the optimizer re-bundled loads again once its late reload is counted", async () => {
  const { server, bundle } = fakeServer();
  const { browser, pages } = fakeBrowser(
    [{ ready: "error", text: STALE_IMPORT, bundle: true }, { goto: timeout(30_000) }, { ready: "1" }],
    { ready: "1" },
    bundle,
  );
  await warmGalleryFrame(server, "agent-pane.chat-width", { browser });
  // The first page's reload arrives only after the optimizer settled; then a stuck goto; then a load.
  expect(pages.length).toBe(3);
  expect(pages.every((page) => page.closed)).toBe(true);
  expect(pages.every((page) => page.gotos.length === 1)).toBe(true);
});

test("a missing module fails on the first load: the optimizer settles and sends no reload", async () => {
  const { server, bundle } = fakeServer();
  for (const target of [server, "http://127.0.0.1:1"] as const) {
    const { browser, pages } = fakeBrowser([{ ready: "error", text: MISSING_MODULE }], { ready: "1" }, bundle);
    await expect(warmGalleryFrame(target, "agent-pane.chat-width", { browser })).rejects.toThrow("Gone.tsx");
    expect(pages.length).toBe(1);
    expect(pages[0]!.closed).toBe(true);
  }
});

test("each goto gets at most NAVIGATION_ATTEMPT_MS of the budget, and less when less is left", async () => {
  const roomy = fakeBrowser([{ ready: "1" }]);
  await warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser: roomy.browser });
  expect(roomy.pages[0]!.gotos[0]!.timeout).toBe(NAVIGATION_ATTEMPT_MS);
  const tight = fakeBrowser([{ ready: "1" }]);
  await warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser: tight.browser, timeoutMs: 5_000 });
  expect(tight.pages[0]!.gotos[0]!.timeout).toBeLessThanOrEqual(5_000);
});

test("an optimizer whose requests never go idle fails at the deadline and closes the page", async () => {
  const { server } = fakeServer({ idle: () => new Promise<void>(() => {}) });
  const { browser, pages } = fakeBrowser([{ ready: "1" }]);
  await expect(warmGalleryFrame(server, "agent-pane.chat-width", { browser, timeoutMs: 50 })).rejects.toThrow(
    "requests did not go idle",
  );
  expect(pages.length).toBe(1);
  expect(pages[0]!.closed).toBe(true);
});

test("a stage that fails to mount for its own reason fails the warm-up at once", async () => {
  const { browser, pages } = fakeBrowser([
    { ready: "error", text: "agent-pane.chat-width failed to mount:\nTypeError: x is undefined" },
  ]);
  await expect(warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser })).rejects.toThrow(
    "TypeError: x is undefined",
  );
  expect(pages.length).toBe(1);
  expect(pages[0]!.closed).toBe(true);
});

test("a refused connection is no reload and fails the warm-up at once", async () => {
  const { browser, pages } = fakeBrowser([
    { goto: new Error("page.goto: net::ERR_CONNECTION_REFUSED at http://127.0.0.1:1/") },
  ]);
  await expect(warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser })).rejects.toThrow(
    "ERR_CONNECTION_REFUSED",
  );
  expect(pages.length).toBe(1);
});

test("Vite's Outdated Optimize Dep loads again, and fails at the deadline with its message if it never clears", async () => {
  const once = fakeBrowser([{ ready: "error", text: OUTDATED }, { ready: "1" }]);
  await warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser: once.browser });
  expect(once.pages.length).toBe(2);
  const never = fakeBrowser([], { ready: "error", text: OUTDATED });
  await expect(
    warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser: never.browser, timeoutMs: 50 }),
  ).rejects.toThrow(/Outdated Optimize Dep.*at the 50 ms deadline/s);
});

// Chrome names only the root module of a failed dynamic import (here mountModel.tsx), not the nested
// request that failed under it: base-check runs on 2026-12-13 failed every gallery stage that way
// and the log never said which module or status. The failure names the requests that failed.
test("a failed dynamic import names the requests that failed under it", () => {
  const failed = [
    "500 Internal Server Error http://127.0.0.1:35565/gallery/src/agent-session/acpmux/model.ts: Transform failed",
    "net::ERR_EMPTY_RESPONSE http://127.0.0.1:35565/gallery/node_modules/.vite/deps/react.js",
  ];
  const named = mountFailure(STALE_IMPORT, failed);
  expect(named).toContain(STALE_IMPORT);
  expect(named).toContain("500 Internal Server Error http://127.0.0.1:35565/gallery/src/agent-session/acpmux/model.ts");
  expect(named).toContain("net::ERR_EMPTY_RESPONSE");
  // At most 8 named, the rest counted.
  const many = Array.from({ length: 11 }, (_, i) => `404 Not Found http://127.0.0.1:1/m${i}.ts`);
  const capped = mountFailure(STALE_IMPORT, many);
  expect(capped).toContain("/m7.ts");
  expect(capped).not.toContain("/m8.ts");
  expect(capped).toContain("3 more");
  // Nothing failed, or another mount error: the message as it was.
  expect(mountFailure(STALE_IMPORT, [])).toBe(STALE_IMPORT);
  expect(mountFailure("TypeError: x is undefined", failed)).toBe("TypeError: x is undefined");
});

test("the matchers name only the optimizer's own evidence and stuck gotos", () => {
  expect(outdatedOptimizeDep(OUTDATED)).toBe(true);
  expect(outdatedOptimizeDep(STALE_IMPORT)).toBe(false);
  expect(outdatedOptimizeDep(null)).toBe(false);
  expect(dynamicImportFailed(STALE_IMPORT)).toBe(true);
  expect(dynamicImportFailed("TypeError: x is undefined")).toBe(false);
  expect(stalled(timeout(84_902))).toBe(true);
  expect(stalled(new Error("TimeoutError: goto: Timeout 84902ms exceeded."))).toBe(false); // name is Error
  expect(
    stalled(Object.assign(new Error("waitForFunction: Timeout 30000ms exceeded."), { name: "TimeoutError" })),
  ).toBe(false);
});

test("warmGalleryFrame memoizes by canonical query key, validates reloadsBefore, and invalidates on full-reload", async () => {
  let middleware: ((req: IncomingMessage, res: ServerResponse) => void) | undefined;
  const hot = { send: (_payload: unknown) => {} };
  const fakeVite = {
    environments: { client: { hot, waitForRequestsIdle: async () => {}, depsOptimizer: undefined } },
    middlewares: {
      use: (route: string, fn: (req: IncomingMessage, res: ServerResponse) => void) => {
        if (route === SHARED_CONTROL) middleware = fn;
      },
    },
  } as unknown as ViteDevServer;
  const plugin = createSharedViteControlPlugin();
  (plugin.configureServer as (server: ViteDevServer) => void)(fakeVite);

  const httpServer = createHttpServer((req, res) => {
    if (req.url?.startsWith(SHARED_CONTROL)) {
      req.url = req.url.slice(SHARED_CONTROL.length) || "/";
      middleware!(req, res);
      return;
    }
    res.end("");
  });
  await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
  const { port } = httpServer.address() as { port: number };
  const control = `http://127.0.0.1:${port}${SHARED_CONTROL}`;
  const standIn = viteStandIn(
    { address: "127.0.0.1", family: "IPv4", port },
    { configFile: "/w/vite.config.gallery-dev.ts" },
  ) as unknown as ViteDevServer;

  try {
    // Missing or stale reloadsBefore must be rejected by POST /warm-gallery.
    const post = async (body: Record<string, unknown>) =>
      (await (
        await fetch(`${control}/warm-gallery`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(body),
        })
      ).json()) as { recorded: boolean; reloads: number };
    expect(await post({ key: "/gallery/frame.html?entry=x", requests: 5 })).toEqual({ recorded: false, reloads: 0 });
    expect(await post({ key: "/gallery/frame.html?entry=x", requests: 5, reloadsBefore: 3 })).toEqual({
      recorded: false,
      reloads: 0,
    });

    const { browser, pages } = fakeBrowser([{ ready: "1" }, { ready: "1" }]);
    await warmGalleryFrame(standIn, "agent-pane.chat-width", {
      browser,
      params: { variant: "a", width: 680 },
    });
    expect(pages.length).toBe(1);

    // Reversed param order resolves to the same canonical cache key and opens no new page.
    await warmGalleryFrame(standIn, "agent-pane.chat-width", {
      browser,
      params: { width: 680, variant: "a" },
    });
    expect(pages.length).toBe(1);

    // A full-reload invalidates the cached gallery entry, so the next file's warm-up opens a page again
    // and then re-populates the cache for subsequent callers at the new reload generation.
    hot.send({ type: "full-reload" });
    const standInAfterReload = viteStandIn(
      { address: "127.0.0.1", family: "IPv4", port },
      { configFile: "/w/vite.config.gallery-dev.ts" },
      1,
    ) as unknown as ViteDevServer;
    await warmGalleryFrame(standInAfterReload, "agent-pane.chat-width", {
      browser,
      params: { variant: "a", width: 680 },
    });
    expect(pages.length).toBe(2);
    await warmGalleryFrame(standInAfterReload, "agent-pane.chat-width", {
      browser,
      params: { width: 680, variant: "a" },
    });
    expect(pages.length).toBe(2);
  } finally {
    await new Promise<void>((resolve) => httpServer.close(() => resolve()));
  }
});

test("warmGalleryFrame throws a deadline error naming timeoutMs without launching a browser when the warm-cache GET times out", async () => {
  const pending: ServerResponse[] = [];
  const httpServer = createHttpServer((req, res) => {
    if (req.url?.startsWith(`${SHARED_CONTROL}/warm-gallery`)) {
      pending.push(res);
      return;
    }
    res.end("");
  });
  await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
  const { port } = httpServer.address() as { port: number };
  const standIn = viteStandIn(
    { address: "127.0.0.1", family: "IPv4", port },
    { configFile: "/w/vite.config.gallery-dev.ts" },
  ) as unknown as ViteDevServer;

  try {
    // No `browser` option: falling through past the deadline would attempt chromium.launch().
    await expect(warmGalleryFrame(standIn, "agent-pane.chat-width", { timeoutMs: 40 })).rejects.toThrow(
      "shared warm cache check exceeded the 40 ms deadline",
    );
  } finally {
    for (const res of pending) res.destroy();
    await new Promise<void>((resolve) => httpServer.close(() => resolve()));
  }
});

test("warmGalleryFrame claims perf budget hits from warm-up pages before closing them", async () => {
  let closed = false;
  let flushedBeforeClose = false;
  let capturedPage: unknown;
  const hit = {
    id: "warm-gallery-claim-test:0",
    kind: "dom-breadth" as const,
    site: "span.cv-shell__output",
    message: "test warm-up hit",
    url: "http://127.0.0.1:1/gallery/frame.html",
  };
  const browser = {
    async newPage() {
      const page = {
        on() {},
        async goto() {},
        async waitForFunction() {},
        async evaluate() {
          return ["1", ""];
        },
        isClosed() {
          return closed;
        },
        frames() {
          return [
            {
              async evaluate() {
                if (!closed) flushedBeforeClose = true;
                return [hit];
              },
            },
          ];
        },
        async close() {
          closed = true;
        },
      };
      capturedPage = page;
      return page;
    },
  };

  await warmGalleryFrame("http://127.0.0.1:1", "agent-pane.chat-width", { browser: browser as never });
  expect(closed).toBe(true);
  expect(flushedBeforeClose).toBe(true);
  // The hit was already claimed by warmGalleryFrame, so claiming again yields nothing.
  expect(await claimPerfBudgetHits(capturedPage as never)).toEqual([]);
});
