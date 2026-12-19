#!/usr/bin/env bun
/// <reference types="bun" />
/**
 * Fast real-browser UI invariant verifier (single Chromium boot, parallel pages).
 *
 * Catches real CSS/layout/runtime invariants that jsdom unit tests cannot observe:
 *   1. Real `document.elementsFromPoint` hit-test non-occlusion for floating overlays/toolbars
 *      (e.g. "Add to chat" above hovered transcript rows with `z-index: 1`).
 *   2. Zero unexpected vertical CLS / layout jumps across status transitions (`Working for 6s` <-> `Thinking`).
 *   3. Zero forced synchronous layouts (DOM write -> layout read inside rAF) during 120Hz scroll bursts.
 *   4. Zero runtime console errors, uncaught pageerrors, broken images/collapsed SVGs, or raw i18n keys.
 *
 * Usage:
 *   bun scripts/verify-ui-invariants.ts [--json] [--concurrency N] [--scenarios a,b] [--inject-bug]
 *   bun scripts/verify-ui-invariants.ts --url http://127.0.0.1:PORT [--floating-selector CSS] [--scroll-selector CSS]
 */
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { chromium, type Browser } from "playwright";
import { NO_PLAYWRIGHT_ON_MACS, playwrightRefusedHere, useSystemChrome } from "../test/support/systemChrome";
import { buildBrowserInvariantInitScript } from "./ui-invariants/engine";
import {
  ALL_BUILTIN_SCENARIOS,
  buildScenarioHtml,
  runBuiltinScenario,
  runUrlInvariants,
  type BuiltinScenarioName,
} from "./ui-invariants/scenarios";
import type { ScenarioResult, VerifierReport } from "./ui-invariants/types";

export type CliOptions = {
  json: boolean;
  concurrency: number;
  scenarios: BuiltinScenarioName[];
  injectBug: boolean;
  url?: string;
  floatingSelector?: string;
  scrollSelector?: string;
};

export function parseCliArgs(argv: readonly string[]): CliOptions {
  let json = false;
  let concurrency = 4;
  let scenarios: BuiltinScenarioName[] = [...ALL_BUILTIN_SCENARIOS];
  let injectBug = false;
  let url: string | undefined;
  let floatingSelector: string | undefined;
  let scrollSelector: string | undefined;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "--json") {
      json = true;
    } else if (arg === "--inject-bug") {
      injectBug = true;
    } else if (arg === "--concurrency" && argv[i + 1]) {
      const parsed = Number(argv[++i]);
      if (Number.isInteger(parsed) && parsed >= 1 && parsed <= 16) concurrency = parsed;
      else throw new Error(`Invalid --concurrency value: ${argv[i]}`);
    } else if (arg === "--scenarios" && argv[i + 1]) {
      const requested = argv[++i]!.split(",")
        .map((s) => s.trim())
        .filter(Boolean);
      const valid = new Set<string>(ALL_BUILTIN_SCENARIOS);
      const invalid = requested.filter((s) => !valid.has(s));
      if (invalid.length > 0) {
        throw new Error(`Unknown scenario(s): ${invalid.join(", ")}. Valid: ${ALL_BUILTIN_SCENARIOS.join(", ")}`);
      }
      scenarios = requested as BuiltinScenarioName[];
    } else if (arg === "--url" && argv[i + 1]) {
      url = argv[++i];
    } else if (arg === "--floating-selector" && argv[i + 1]) {
      floatingSelector = argv[++i];
    } else if (arg === "--scroll-selector" && argv[i + 1]) {
      scrollSelector = argv[++i];
    } else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: bun scripts/verify-ui-invariants.ts [--json] [--concurrency N] [--scenarios a,b] [--inject-bug] [--url URL --floating-selector CSS --scroll-selector CSS]",
      );
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return { json, concurrency, scenarios, injectBug, url, floatingSelector, scrollSelector };
}

export async function startScenarioServer(webviewsRoot: string): Promise<{
  server: http.Server;
  baseUrl: string;
}> {
  const valid = new Set<string>(ALL_BUILTIN_SCENARIOS);
  const server = http.createServer((req, res) => {
    const parsed = new URL(req.url ?? "/", "http://127.0.0.1");
    const match = /^\/scenario\/([a-z0-9-]+)$/.exec(parsed.pathname);
    if (!match || !valid.has(match[1]!)) {
      res.writeHead(404, { "content-type": "text/plain" });
      res.end("Not found");
      return;
    }
    const injectBug = parsed.searchParams.get("bug") === "1";
    const html = buildScenarioHtml(match[1]! as BuiltinScenarioName, webviewsRoot, { injectBug });
    res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
    res.end(html);
  });

  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => resolve());
  });
  const addr = server.address();
  if (!addr || typeof addr === "string") throw new Error("Failed to bind local scenario server");
  return { server, baseUrl: `http://127.0.0.1:${addr.port}` };
}

export async function runWithBrowser(
  browser: Browser,
  webviewsRoot: string,
  options: Omit<CliOptions, "json">,
  browserLaunchMs: number,
): Promise<VerifierReport> {
  const totalStart = performance.now();
  const initScript = buildBrowserInvariantInitScript();
  const context = await browser.newContext({ viewport: { width: 1280, height: 800 } });
  await context.addInitScript(initScript);

  let serverStartMs = 0;
  let server: http.Server | undefined;
  let baseUrl = "";
  const results: ScenarioResult[] = [];

  try {
    if (options.url) {
      const page = await context.newPage();
      try {
        results.push(
          await runUrlInvariants(page, options.url, {
            floatingSelector: options.floatingSelector,
            scrollSelector: options.scrollSelector,
          }),
        );
      } finally {
        await page.close();
      }
    } else {
      const srvStart = performance.now();
      const started = await startScenarioServer(webviewsRoot);
      server = started.server;
      baseUrl = started.baseUrl;
      serverStartMs = Math.round(performance.now() - srvStart);

      const queue = [...options.scenarios];
      const workerCount = Math.min(options.concurrency, Math.max(1, queue.length));
      const ordered = new Map<BuiltinScenarioName, ScenarioResult>();

      await Promise.all(
        Array.from({ length: workerCount }, async () => {
          const page = await context.newPage();
          try {
            while (queue.length > 0) {
              const name = queue.shift();
              if (!name) break;
              const result = await runBuiltinScenario(page, baseUrl, name, { injectBug: options.injectBug });
              ordered.set(name, result);
            }
          } finally {
            await page.close();
          }
        }),
      );

      for (const name of options.scenarios) {
        const res = ordered.get(name);
        if (res) results.push(res);
      }
    }
  } finally {
    await context.close();
    const activeServer = server;
    if (activeServer) {
      await new Promise<void>((resolve) => activeServer.close(() => resolve()));
    }
  }

  return {
    passed: results.every((r) => r.passed),
    browserLaunchMs,
    serverStartMs,
    totalMs: Math.round(browserLaunchMs + (performance.now() - totalStart)),
    concurrency: options.url ? 1 : Math.min(options.concurrency, Math.max(1, options.scenarios.length)),
    scenarios: results,
  };
}

export async function runUiInvariantsCli(
  argv: readonly string[],
  env: Record<string, string | undefined> = process.env,
  platform: string = process.platform,
): Promise<number> {
  const options = parseCliArgs(argv);
  if (playwrightRefusedHere(env, platform)) {
    console.error(NO_PLAYWRIGHT_ON_MACS);
    return 2;
  }

  const webviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
  useSystemChrome(chromium, env);

  const launchStart = performance.now();
  const browser = await chromium.launch({ headless: true });
  const browserLaunchMs = Math.round(performance.now() - launchStart);

  try {
    const report = await runWithBrowser(browser, webviewsRoot, options, browserLaunchMs);
    if (options.json) {
      console.log(JSON.stringify(report, null, 2));
    } else {
      console.log(
        `UI invariants: ${report.passed ? "PASS" : "FAIL"} (${report.totalMs}ms total; browser=${report.browserLaunchMs}ms, server=${report.serverStartMs}ms, workers=${report.concurrency})`,
      );
      for (const s of report.scenarios) {
        const summary = Object.entries(s.metrics)
          .map(([k, v]) => `${k}=${String(v)}`)
          .join(" ");
        console.log(`  [${s.passed ? "PASS" : "FAIL"}] ${s.name} (${s.durationMs}ms) ${summary}`);
        for (const v of s.violations) {
          console.log(`    - (${v.kind}) ${v.message}`);
        }
      }
    }
    return report.passed ? 0 : 1;
  } finally {
    await browser.close();
  }
}

if (import.meta.main) {
  runUiInvariantsCli(process.argv.slice(2))
    .then((code) => {
      process.exit(code);
    })
    .catch((err) => {
      console.error(err instanceof Error ? err.message : String(err));
      process.exit(1);
    });
}
