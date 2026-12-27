// Real Chromium coverage for the Particle picker and consent bridge. The component tests cover the reducers,
// while this file clicks the actual browser DOM and records the synthetic bridge traffic at the edge.
import { afterAll, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { galleryFrame, warmGalleryFrame } from "./support/galleryFrame";
import { probeEngineOrSkip, requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

type ParticleCall = { kind: "ticket" | "ask"; value: string; ticket?: string };
type ParticleWindow = Window & {
  __particleInference: {
    open(): Promise<string>;
    calls(): ParticleCall[];
    resetCalls(): void;
    modeFor(place: "local" | "cloud", model: string): string | undefined;
  };
};

await requireBrowserLane("particle-inference-browser.test.ts", async () => {
  setDefaultTimeout(120_000);
  const executablePath = process.env.CMUX_CHROME_HEADLESS_SHELL;
  const launchOptions = { headless: true as const, ...(executablePath ? { executablePath } : {}) };
  const engine = {
    launch: (options: { headless: true; timeout: 30_000 }) => chromium.launch({ ...options, ...launchOptions }),
    executablePath: () => executablePath ?? chromium.executablePath(),
  };
  if (!(await probeEngineOrSkip("Particle inference browser journey", "chromium", engine))) return;

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const consentPath = "/test/browser/particle-inference.harness.html";
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  let port = 0;

  beforeAll(async () => {
    vite = await createServer({
      root: webviews,
      configFile: path.join(webviews, "vite.config.ts"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    port = (vite.httpServer!.address() as { port: number }).port;
    await warmViteServer(vite, consentPath);
    const warmBrowser = await chromium.launch(launchOptions);
    try {
      await warmGalleryFrame(vite, ["agent-pane.composer-pickers"], {
        browser: warmBrowser,
        params: { variant: "local-free" },
      });
    } finally {
      await warmBrowser.close();
    }
    browser = await chromium.launch(launchOptions);
  });

  afterAll(async () => {
    await browser?.close();
    await vite?.close();
  });

  async function openConsent(): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 720, height: 560 } });
    await page.goto(`http://127.0.0.1:${port}${consentPath}`);
    await page.waitForFunction(() => "__particleInference" in window);
    await page.evaluate(() => (window as ParticleWindow).__particleInference.resetCalls());
    await page.evaluate(() => (window as ParticleWindow).__particleInference.open());
    await page.getByTestId("inference-consent-agree").waitFor();
    // The known status is refreshed behind the already-visible sheet. Keep the browser assertion focused on
    // writes caused by the person's decision, rather than that read-only refresh.
    await page.waitForFunction(() =>
      (window as ParticleWindow).__particleInference
        .calls()
        .some((call) => call.kind === "ask" && call.value === "status"),
    );
    await page.evaluate(() => (window as ParticleWindow).__particleInference.resetCalls());
    return page;
  }

  test("refusing shared-data consent leaves no bridge write", async () => {
    const page = await openConsent();
    expect(await page.getByTestId("inference-consent-models").textContent()).toContain("Particle-1");
    await page.getByTestId("inference-consent-not-now").click();
    await page.getByTestId("inference-consent-agree").waitFor({ state: "detached" });
    expect(await page.evaluate(() => (window as ParticleWindow).__particleInference.calls())).toEqual([]);
    await page.close();
  });

  test("agreeing uses one press ticket and keeps the selected free route", async () => {
    const page = await openConsent();
    await page.getByTestId("inference-consent-agree").click();
    await page.getByTestId("inference-consent-agree").waitFor({ state: "detached" });
    await page.waitForFunction(() => (window as ParticleWindow).__particleInference.calls().length === 2);
    expect(await page.evaluate(() => (window as ParticleWindow).__particleInference.calls())).toEqual([
      { kind: "ticket", value: "agree" },
      { kind: "ask", value: "agree", ticket: "synthetic-agreement-ticket" },
    ]);
    expect(
      await page.evaluate(() =>
        (window as ParticleWindow).__particleInference.modeFor("local", "particle-ai/particle-1"),
      ),
    ).toBe("free");
    await page.close();
  });

  async function picker(variant: string): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 720, height: 640 } });
    await page.goto(`http://127.0.0.1:${port}${galleryFrame("agent-pane.composer-pickers", { variant })}`);
    // These variants open Model themselves and check the rendered labels, geometry and focus.
    // The frame is ready only after those interactions finish. The gallery separately grades frame timing.
    await page.waitForFunction(() => ["1", "error"].includes(document.documentElement.dataset.galleryReady ?? ""));
    expect(await page.evaluate(() => document.documentElement.dataset.galleryReady)).toBe("1");
    const report = await page.evaluate(() => window.cmuxGalleryPlayReport);
    expect(report).toBeDefined();
    expect(report?.error).toBeUndefined();
    expect(report?.motion?.status).not.toBe("fail");
    expect(report?.steps.flatMap((step) => step.popupProblems ?? [])).toEqual([]);
    await page.locator('.acpmux-cols-list[role="listbox"] .acpmux-cols-row[role="option"]').first().waitFor();
    return page;
  }

  test("without the Cloud bridge, local consent opens Settings and never replays the pick", async () => {
    const page = await picker("local-free");
    const account = await page.evaluateHandle(async () => {
      const url = "/src/agent-session/acpmux/cloudV2Inference.ts";
      const { cloudInference }: typeof import("../src/agent-session/acpmux/cloudV2Inference") = await import(
        /* @vite-ignore */ url
      );
      const current = cloudInference.get();
      if (!current?.retention) throw new Error("No gallery inference status");
      const links: string[] = [];
      window.addEventListener("click", (event) => {
        const link = (event.target as Element).closest("a");
        if (!link) return;
        event.preventDefault();
        links.push(link.href);
      });
      cloudInference.clearDraftModes();
      cloudInference.hear({
        "cmux.cloud": {
          inference: { ...current, retention: { ...current.retention, active: false, consented_at: null } },
        },
      });
      return {
        agreeInSettings: () => cloudInference.hear({ "cmux.cloud": { inference: current } }),
        read: () => ({
          links,
          asking: Boolean(cloudInference.consent()),
          pinned: cloudInference.draftModeFor({ place: "local", agent: "claude", model: "moonshotai/kimi-k3.1-pro" }),
        }),
      };
    });
    // Pick a different model from the current Particle-1 so an accidental switch is observable.
    const rows = page.locator('.acpmux-cols-list[role="listbox"] .acpmux-cols-row[role="option"]');
    await rows.filter({ hasText: "Kimi K3.1 Pro" }).click();
    const held = { links: ["cmux://settings/models"], asking: false, pinned: undefined };
    expect(await account.evaluate((state) => state.read())).toEqual(held);
    expect(await rows.first().getAttribute("aria-selected")).toBe("true");
    // The current model may also need consent, for example after a revocation.
    await rows.first().click();
    held.links.push("cmux://settings/models");
    expect(await account.evaluate((state) => state.read())).toEqual(held);
    expect(await account.evaluate((state) => state.agreeInSettings())).toBe(true);
    expect(await account.evaluate((state) => state.read())).toEqual(held);
    expect(await rows.first().getAttribute("aria-selected")).toBe("true");
    await page.close();
  });

  test("free local and Cloud pickers expose all Particle models with non-ZDR labels", async () => {
    for (const variant of ["local-free", "cloud-free"]) {
      const page = await picker(variant);
      const rows = page.locator('.acpmux-cols-list[role="listbox"] .acpmux-cols-row[role="option"]');
      expect(await rows.count()).toBe(4);
      expect(await rows.nth(0).locator(".acpmux-cols-name").textContent()).toBe("Particle-1");
      expect(await rows.nth(0).locator(".acpmux-cols-tag").textContent()).toBe("Free · Non-ZDR");
      expect(await rows.nth(2).locator(".acpmux-cols-tag").textContent()).toBe("Free · Non-ZDR");
      await page.close();
    }
  });

  test("a catalog refresh removes a local model that no longer names a route", async () => {
    const page = await picker("local-free");
    const names = page.locator('.acpmux-cols-list[role="listbox"] .acpmux-cols-row[role="option"] .acpmux-cols-name');
    const stale = names.filter({ hasText: /^DeepSeek V4\.1 Flash$/ });
    const original = await names.allTextContents();
    expect(original).toContain("DeepSeek V4.1 Flash");
    // Reproduce a rolling deployment while the picker is open. The provider and tier stay the same.
    await page.evaluate(async () => {
      const url = "/src/agent-session/acpmux/cloudV2Inference.ts";
      const { cloudInference }: typeof import("../src/agent-session/acpmux/cloudV2Inference") = await import(
        /* @vite-ignore */ url
      );
      const status = cloudInference.get();
      if (!status?.offer) throw new Error("No gallery offers");
      const offer = status.offer.map((row) => {
        if (row.model !== "deepseek-ai/deepseek-v41-flash-1017") return row;
        const legacy = { ...row };
        delete legacy.inference_mode;
        return legacy;
      });
      cloudInference.hear({ "cmux.cloud": { inference: { ...status, offer } } });
    });
    await stale.waitFor({ state: "detached" });
    expect(await names.allTextContents()).toEqual(original.filter((name) => name !== "DeepSeek V4.1 Flash"));
    await page.close();
  });

  test("prepaid ZDR remains an explicit action instead of silently downgrading", async () => {
    const page = await picker("cloud-prepaid");
    const action = page.locator(".acpmux-cols-credits");
    // Keyboard navigation highlights DeepSeek and tabs to its action. It must leave the free
    // Particle-1 row selected until the user explicitly chooses another route.
    expect(await action.textContent()).toBe("Use credits · ZDR · DeepSeek V4.1 Flash");
    expect(await action.isEnabled()).toBe(true);
    expect(await action.evaluate((button) => document.activeElement === button)).toBe(true);
    const selected = page.locator('.acpmux-cols-row[role="option"][aria-selected="true"]');
    expect(await selected.locator(".acpmux-cols-name").textContent()).toBe("Particle-1");
    expect(await selected.locator(".acpmux-cols-tag").textContent()).toBe("Free · Non-ZDR");
    await page.close();
  });
});
