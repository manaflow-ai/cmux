// Real-browser verification for the persistent warm headless Chromium visual-proof daemon:
// proves cold->warm speedup (<1.5s 2x Retina shots), strict ephemeral context isolation
// (zero cross-shot state leakage), real invariant violation detection, pixel-diff accuracy,
// CDP 120Hz frame-budget telemetry, and clean shutdown with zero orphan Chromium processes.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { chromium } from "playwright";
import { VisualProofDaemon } from "../scripts/visual-proof/daemon";
import type { DaemonStatus, VisualProofShotResponse } from "../scripts/visual-proof/types";
import { requestDaemon, type DaemonTarget } from "../scripts/visual-proof-daemon";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("visual-proof-daemon-browser.test.ts", async () => {
  setDefaultTimeout(60_000);
  if (!(await probeEngineOrSkip("visual-proof-daemon-browser.test.ts", "chromium", chromium))) return;

  let tmpDir = "";
  let socketPath = "";
  let stateFilePath = "";
  let daemon: VisualProofDaemon | undefined;
  let target: DaemonTarget;
  let sharedOriginServer: http.Server | undefined;
  let sharedOriginUrl = "";

  const CLEAN_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    :root { --vp-surface: #161822; --vp-accent: #38bdf8; }
    * { box-sizing: border-box; }
    body { margin: 0; padding: 24px; font-family: system-ui, sans-serif; background: var(--vp-surface); color: #f8fafc; }
    .card { width: 420px; padding: 20px; background: #1e2230; border: 1px solid #334155; border-radius: 10px; }
    .badge { display: inline-block; padding: 4px 10px; background: #0369a1; color: #ffffff; border-radius: 6px; font-size: 13px; }
    .pill-row { display: flex; gap: 12px; margin-top: 12px; }
    .pill { padding: 6px 12px; background: #0f172a; color: #e2e8f0; border-radius: 6px; }
  </style>
</head>
<body>
  <div class="card" data-testid="hero-card">
    <span class="badge" data-testid="hero-badge">Ready</span>
    <h1>Visual Proof</h1>
    <p>Deterministic 2x Retina capture and DOM invariant telemetry.</p>
    <div class="pill-row">
      <div class="pill" data-testid="pill-a">Alpha</div>
      <div class="pill" data-testid="pill-b">Beta</div>
    </div>
  </div>
</body>
</html>`;

  const BUGGY_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <style>
    :root { --vp-accent: #ff0000; }
    body { margin: 0; font-family: system-ui, sans-serif; background: #888888; color: #777777; }
    .overflow-box { width: 1200px; height: 24px; background: #222; color: #fff; }
    .clipped { width: 36px; height: 18px; overflow: hidden; white-space: nowrap; color: #ffffff; background: #111111; }
    .overlap-wrap { position: relative; height: 48px; }
    .overlap-item { position: absolute; top: 4px; width: 120px; height: 32px; background: #0f172a; color: #f8fafc; }
    .overlap-a { left: 10px; }
    .overlap-b { left: 60px; }
    .floating-target { position: fixed; left: 20px; top: 140px; width: 140px; height: 32px; z-index: 1; background: #0284c7; color: #ffffff; }
    .occluder { position: fixed; left: 10px; top: 130px; width: 180px; height: 52px; z-index: 10; background: rgba(15, 23, 42, 0.9); color: #ffffff; }
    .low-contrast { background: #888888; color: #777777; padding: 4px; }
    #thrash-scroller { height: 120px; width: 300px; overflow-y: auto; margin-top: 80px; background: #111; color: #fff; }
    .spacer { height: 2000px; }
  </style>
</head>
<body>
  <div class="overflow-box">Wide overflowing banner</div>
  <div class="clipped" data-testid="clipped-label">This text is intentionally much too wide for 36px</div>
  <div class="overlap-wrap">
    <div class="overlap-item overlap-a">First</div>
    <div class="overlap-item overlap-b">Second</div>
  </div>
  <div class="low-contrast" data-testid="low-contrast-text">Hard to read low contrast</div>
  <button class="floating-target" data-testid="floating-btn">Action</button>
  <div class="occluder">Covering layer</div>
  <div id="thrash-scroller"><div class="spacer">Scrollable content</div></div>
  <script>
    console.error("synthetic console error for invariant test");
    setTimeout(() => { throw new Error("synthetic uncaught pageerror"); }, 0);
    const scroller = document.getElementById("thrash-scroller");
    let lastTop = -1;
    function syncScrollInRaf() {
      if (scroller.scrollTop !== lastTop) {
        lastTop = scroller.scrollTop;
        scroller.classList.toggle("is-thrashing");
        scroller.style.setProperty("transform", "translateY(" + (lastTop % 4) + "px)");
        void scroller.getBoundingClientRect();
      }
      requestAnimationFrame(syncScrollInRaf);
    }
    requestAnimationFrame(syncScrollInRaf);
  </script>
</body>
</html>`;

  beforeAll(async () => {
    tmpDir = await fsp.mkdtemp(path.join(os.tmpdir(), "cmux-vp-test-"));
    socketPath = path.join(tmpDir, "vp.sock");
    stateFilePath = path.join(tmpDir, "vp.json");
    target = { socketPath, stateFilePath };

    sharedOriginServer = http.createServer((req, res) => {
      const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
      if (parsed.pathname === "/state-test") {
        res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
        res.end(`<!doctype html><html><body style="background:#111;color:#fff;font-family:system-ui">
          <div id="state-report"></div>
          <script>
            const params = new URLSearchParams(location.search);
            if (params.get("write") === "1") {
              localStorage.setItem("vp_leak", "contaminated");
              sessionStorage.setItem("vp_sess", "contaminated");
              document.cookie = "vp_cookie=contaminated; path=/";
              document.body.dataset.mutated = "yes";
            }
            const report = {
              ls: localStorage.getItem("vp_leak"),
              ss: sessionStorage.getItem("vp_sess"),
              cookie: document.cookie,
              mutated: document.body.dataset.mutated ?? null,
            };
            document.getElementById("state-report").textContent = JSON.stringify(report);
          </script>
        </body></html>`);
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });
    await new Promise<void>((resolve, reject) => {
      sharedOriginServer!.once("error", reject);
      sharedOriginServer!.listen(0, "127.0.0.1", () => resolve());
    });
    const addr = sharedOriginServer.address() as { port: number };
    sharedOriginUrl = `http://127.0.0.1:${addr.port}/state-test`;

    daemon = new VisualProofDaemon({
      socketPath,
      stateFilePath,
      idleTimeoutMs: 0,
    });
    await daemon.start();
  });

  afterAll(async () => {
    await daemon?.stop();
    if (sharedOriginServer) {
      await new Promise<void>((resolve) => sharedOriginServer!.close(() => resolve()));
    }
    if (tmpDir) {
      await fsp.rm(tmpDir, { recursive: true, force: true }).catch(() => {});
    }
  });

  describe("warm headless Chromium visual-proof daemon", () => {
    test("serves crisp 2x Retina PNG + DOM geometry + CDP telemetry under 1.5s and beats cold Chromium launch", async () => {
      const shotRequest = {
        html: CLEAN_HTML,
        width: 640,
        height: 400,
        deviceScaleFactor: 2,
        theme: "dark" as const,
        selectors: ['[data-testid="hero-card"]', '[data-testid="hero-badge"]'],
        noOverlapSelectors: [".pill"],
        cssVars: ["--vp-surface", "--vp-accent"],
        expectedCssVars: { "--vp-surface": "#161822", "--vp-accent": "#38bdf8" },
        telemetry: true,
        telemetryFrames: 0,
      };

      // Apples-to-apples cold baseline: cold Chromium boot + identical shot + teardown.
      const coldStart = performance.now();
      const coldDaemon = new VisualProofDaemon({ port: 0, idleTimeoutMs: 0 });
      await coldDaemon.start();
      try {
        await coldDaemon.captureShot(shotRequest);
      } finally {
        await coldDaemon.stop();
      }
      const coldMs = Math.round(performance.now() - coldStart);

      const outPath = path.join(tmpDir, "clean-2x.png");
      // Warm up compositor once, then measure warm Unix-socket shot round-trip.
      await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", shotRequest);

      const warmStart = performance.now();
      const res = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        ...shotRequest,
        outPath,
      });
      const warmRoundTripMs = Math.round(performance.now() - warmStart);

      // Also verify multi-frame 120Hz rAF telemetry sampling mode.
      const rafRes = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        ...shotRequest,
        telemetryFrames: 6,
      });

      console.log(
        `visual-proof timing: cold=${coldMs}ms -> warm=${warmRoundTripMs}ms (daemon=${res.data.timings.totalMs}ms, ctx=${res.data.timings.contextCreateMs}ms, shot=${res.data.timings.screenshotMs}ms, with6Raf=${rafRes.data.timings.totalMs}ms)`,
      );

      expect(res.status).toBe(200);
      expect(res.data.ok).toBe(true);
      expect(res.data.violations).toEqual([]);
      expect(res.data.screenshot.width).toBe(1280);
      expect(res.data.screenshot.height).toBe(800);
      expect(fs.existsSync(outPath)).toBe(true);
      expect(res.data.geometry.selectors[0]?.rect?.width).toBe(420);
      expect(res.data.geometry.cssVars["--vp-accent"]).toBe("#38bdf8");
      expect(res.data.telemetry?.domNodes).toBeGreaterThan(0);
      expect(res.data.telemetry?.jsHeapUsedBytes).toBeGreaterThan(0);
      expect(rafRes.status).toBe(200);
      expect(rafRes.data.telemetry?.frameCount).toBeGreaterThanOrEqual(4);
      expect(warmRoundTripMs).toBeLessThan(1500);
      expect(warmRoundTripMs).toBeLessThan(coldMs);
      expect(rafRes.data.timings.totalMs).toBeLessThan(1500);
    });

    test("isolates ephemeral BrowserContexts with zero cross-shot state leakage", async () => {
      const dirty = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        url: `${sharedOriginUrl}?write=1`,
        width: 400,
        height: 300,
        selectors: ["#state-report"],
        telemetry: false,
      });
      expect(dirty.status).toBe(200);
      const dirtyState = JSON.parse(dirty.data.geometry.selectors[0]?.text ?? "{}");
      expect(dirtyState).toEqual({
        ls: "contaminated",
        ss: "contaminated",
        cookie: "vp_cookie=contaminated",
        mutated: "yes",
      });

      const clean = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        url: sharedOriginUrl,
        width: 400,
        height: 300,
        selectors: ["#state-report"],
        telemetry: false,
      });
      expect(clean.status).toBe(200);
      const cleanState = JSON.parse(clean.data.geometry.selectors[0]?.text ?? "{}");
      expect(cleanState).toEqual({
        ls: null,
        ss: null,
        cookie: "",
        mutated: null,
      });
    });

    test("catches overflow, clipped text, overlap, occlusion, low contrast, CSS var drift, console/page errors, and scroll FSL", async () => {
      const res = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        html: BUGGY_HTML,
        width: 800,
        height: 600,
        deviceScaleFactor: 2,
        hitTestSelectors: ['[data-testid="floating-btn"]'],
        noOverlapSelectors: [".overlap-item"],
        expectedCssVars: { "--vp-accent": "#38bdf8" },
        actions: [{ type: "waitMs", ms: 20 }],
        telemetry: true,
        telemetryFrames: 8,
        telemetryScrollSelector: "#thrash-scroller",
      });

      expect(res.status).toBe(200);
      expect(res.data.ok).toBe(false);
      const kinds = new Set(res.data.violations.map((v) => v.kind));
      expect(kinds.has("horizontal-overflow")).toBe(true);
      expect(kinds.has("clipped-text")).toBe(true);
      expect(kinds.has("element-overlap")).toBe(true);
      expect(kinds.has("hit-test-occluded")).toBe(true);
      expect(kinds.has("contrast-fail")).toBe(true);
      expect(kinds.has("css-var-mismatch")).toBe(true);
      expect(kinds.has("console-error")).toBe(true);
      expect(kinds.has("page-error")).toBe(true);
      expect(kinds.has("forced-sync-layout")).toBe(true);
      expect(res.data.telemetry?.forcedSyncLayouts).toBeGreaterThan(0);
    });

    test("computes pixel-diff summary and diff bounding box between before and after shots", async () => {
      const beforePath = path.join(tmpDir, "diff-before.png");
      const afterPath = path.join(tmpDir, "diff-after.png");
      const diffOutPath = path.join(tmpDir, "diff-out.png");

      const makeBoxHtml = (color: string) =>
        `<!doctype html><html><body style="margin:0;background:#101218"><div style="position:absolute;left:50px;top:60px;width:40px;height:30px;background:${color}"></div></body></html>`;

      const beforeRes = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        html: makeBoxHtml("#10b981"),
        outPath: beforePath,
        width: 300,
        height: 200,
        deviceScaleFactor: 2,
        telemetry: false,
      });
      expect(beforeRes.status).toBe(200);

      const afterRes = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        html: makeBoxHtml("#ef4444"),
        outPath: afterPath,
        beforePath,
        diffOutPath,
        width: 300,
        height: 200,
        deviceScaleFactor: 2,
        telemetry: false,
      });
      expect(afterRes.status).toBe(200);
      expect(afterRes.data.diff).toBeDefined();
      expect(afterRes.data.diff!.dimensionMismatch).toBe(false);
      // 40x30 CSS px at 2x Retina = 80x60 = 4,800 physical pixels.
      expect(afterRes.data.diff!.changedPixels).toBe(4800);
      expect(afterRes.data.diff!.diffBounds).toEqual({ x: 100, y: 120, width: 80, height: 60 });
      expect(fs.existsSync(diffOutPath)).toBe(true);
    });

    test("ignores non-rendered 0x0 SVG filter holders while still flagging collapsed visible icon SVGs", async () => {
      const cleanGlassHtml = `<!doctype html><html><body style="margin:0;background:#101218;color:#f4f4f6">
        <div style="padding:16px">Glass surface ready</div>
        <svg aria-hidden="true" width="0" height="0" style="position:absolute;width:0;height:0;overflow:hidden;pointer-events:none">
          <filter id="glass-blur"><feGaussianBlur stdDeviation="8" /></filter>
        </svg>
        <div style="display:none"><svg class="hidden-parent-icon" viewBox="0 0 16 16"><path d="M0 0h16v16z"/></svg></div>
      </body></html>`;
      const cleanRes = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        html: cleanGlassHtml,
        width: 400,
        height: 240,
        telemetry: true,
        telemetryFrames: 4,
      });
      expect(cleanRes.status).toBe(200);
      expect(cleanRes.data.ok).toBe(true);
      expect(cleanRes.data.violations).toEqual([]);
      expect(cleanRes.data.telemetry?.displayRefreshHz).toBeGreaterThanOrEqual(60);
      expect(cleanRes.data.telemetry?.vsyncPeriodMs).toBeGreaterThan(0);

      const brokenIconHtml = `<!doctype html><html><body style="margin:0;background:#101218;color:#f4f4f6">
        <div style="padding:16px">Broken icon test</div>
        <svg class="collapsed-icon" viewBox="0 0 16 16" style="width:0;height:0"><path d="M0 0h16v16z"/></svg>
      </body></html>`;
      const brokenRes = await requestDaemon<VisualProofShotResponse>(target, "POST", "/shot", {
        html: brokenIconHtml,
        width: 400,
        height: 240,
        telemetry: false,
      });
      expect(brokenRes.status).toBe(200);
      expect(brokenRes.data.ok).toBe(false);
      expect(brokenRes.data.violations.some((v) => v.kind === "broken-media")).toBe(true);
    });

    test("surfaces browser console errors and URL diagnostics when navigation wait times out", async () => {
      const html = `<!doctype html><html><body><script>console.error("simulated-vite-import-error");</script><p>Loading stage</p></body></html>`;
      const res = await requestDaemon<VisualProofShotResponse & { error?: string }>(target, "POST", "/shot", {
        html,
        waitForSelector: "#never-mounts",
        timeoutMs: 400,
        telemetry: false,
      });
      expect(res.status).toBe(500);
      expect(res.data.error ?? "").toContain("simulated-vite-import-error");
      expect(res.data.error ?? "").toContain("url=");
    });

    test("shuts down cleanly via /shutdown with zero orphan Chromium processes and unlinked socket", async () => {
      const isolatedSock = path.join(tmpDir, "shutdown-test.sock");
      const isolatedState = path.join(tmpDir, "shutdown-test.json");
      const isolatedTarget: DaemonTarget = { socketPath: isolatedSock, stateFilePath: isolatedState };
      const isolatedDaemon = new VisualProofDaemon({
        socketPath: isolatedSock,
        stateFilePath: isolatedState,
        idleTimeoutMs: 0,
      });
      const started = await isolatedDaemon.start();
      expect(started.running).toBe(true);
      expect(fs.existsSync(isolatedSock)).toBe(true);

      const statusRes = await requestDaemon<DaemonStatus>(isolatedTarget, "GET", "/status");
      expect(statusRes.status).toBe(200);
      const browserPid = statusRes.data.browserPid;

      const stopRes = await requestDaemon<{ ok: boolean; stopping: boolean }>(isolatedTarget, "POST", "/shutdown");
      expect(stopRes.status).toBe(200);
      expect(stopRes.data.stopping).toBe(true);

      await isolatedDaemon.whenStopped();
      expect(fs.existsSync(isolatedSock)).toBe(false);
      if (browserPid) {
        let alive = true;
        try {
          process.kill(browserPid, 0);
        } catch {
          alive = false;
        }
        expect(alive).toBe(false);
      }
    });
  });
});
