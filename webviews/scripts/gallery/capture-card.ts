// Capture a screenshot (.png) or interaction clip (.mp4) of a built 1:1 gallery card HTML
// through cmux's bundled `cmux-browser-host` (background tab, zero focus stolen, no Playwright
// install required on Macs).
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";

export type CaptureStep = {
  click?: string;
  fill?: { selector: string; value: string };
  select?: { selector: string; value: string };
  waitMs?: number;
};

export type CaptureOptions = {
  html: string;
  screenshot?: string;
  video?: string;
  viewport: { width: number; height: number };
  fps?: number;
  steps?: readonly CaptureStep[];
  timeoutMs?: number;
};

export type CaptureResult = {
  screenshot?: string;
  video?: string;
  frames?: number;
  captureMs: number;
};

const IMAGE_LINE = /\[Image\s+\d+x\d+\s+\w+:\s+([^\]]+)\]/g;

/** Parses `WxH` viewport text into positive integer dimensions. */
export function parseViewport(raw: string): { width: number; height: number } {
  const match = /^(\d+)x(\d+)$/i.exec(raw.trim());
  if (!match) throw new Error(`--viewport must look like WxH (e.g. 720x420), got ${JSON.stringify(raw)}`);
  const width = Number(match[1]);
  const height = Number(match[2]);
  if (width < 200 || width > 3840 || height < 120 || height > 2160) {
    throw new Error(`--viewport dimensions out of range (200..3840 x 120..2160): ${raw}`);
  }
  return { width, height };
}

/** Finds cmux's bundled `cmux-browser-host` executable without requiring global PATH edits. */
export function findBrowserHostBinary(): string {
  const candidates = [
    process.env.CMUX_BROWSER_HOST_BIN,
    "/Applications/cmux NIGHTLY.app/Contents/Resources/bin/cmux-browser-host",
    "/Applications/cmux.app/Contents/Resources/bin/cmux-browser-host",
  ].filter((item): item is string => Boolean(item));
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) return candidate;
  }
  try {
    const resolved = execFileSync("which", ["cmux-browser-host"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
    if (resolved) return resolved;
  } catch {
    // Fall through to helpful error below.
  }
  throw new Error(
    "cmux-browser-host not found (checked CMUX_BROWSER_HOST_BIN, /Applications/cmux NIGHTLY.app, /Applications/cmux.app, and PATH).",
  );
}

/** Extracts saved image paths printed by `cmux-browser-host`'s `screenshot()` helper. */
export function extractSavedImagePaths(output: string): string[] {
  const paths: string[] = [];
  for (const match of output.matchAll(IMAGE_LINE)) {
    const file = match[1]?.trim();
    if (file) paths.push(file);
  }
  return paths;
}

const FRAMES_PREFIX = "CMUX_CARD_FRAMES ";

/** Extracts the frame directory and PNG paths printed by `buildCaptureScript`. */
export function extractCapturedFrames(output: string): { dir?: string; frames: string[] } {
  for (const line of output.split(/\r?\n/)) {
    const idx = line.indexOf(FRAMES_PREFIX);
    if (idx < 0) continue;
    const parsed = JSON.parse(line.slice(idx + FRAMES_PREFIX.length)) as { dir?: string; frames?: string[] };
    if (Array.isArray(parsed.frames)) {
      return { dir: parsed.dir, frames: parsed.frames.filter((item): item is string => typeof item === "string") };
    }
  }
  return { frames: extractSavedImagePaths(output) };
}

/** Builds the one-shot REPL script that loads a served gallery card and writes PNG frame(s) into the browser host's own temp dir. */
export function buildCaptureScript(input: {
  url: string;
  viewport: { width: number; height: number };
  wantVideo: boolean;
  steps?: readonly CaptureStep[];
}): string {
  const steps = input.steps ?? [];
  return [
    `const tab = await tabs.open(${JSON.stringify(input.url)}, { background: true });`,
    'const frameDir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-card-cap-"));',
    "const frames = [];",
    "try {",
    `  await tab.setViewportSize({ width: ${input.viewport.width}, height: ${input.viewport.height} });`,
    '  await tab.waitForFunction(() => document.documentElement.dataset.galleryCardReady === "1", { timeout: 20000 });',
    "  await sleep(160);",
    "  const snap = async () => {",
    '    const out = path.join(frameDir, `frame-${String(frames.length + 1).padStart(4, "0")}.png`);',
    "    await screenshot(tab, { path: out });",
    "    frames.push(out);",
    "  };",
    "  await snap();",
    ...(input.wantVideo
      ? [
          `  const steps = ${JSON.stringify(steps)};`,
          "  if (steps.length > 0) {",
          "    for (const step of steps) {",
          "      if (step.click) await tab.locator(step.click).first().click();",
          "      if (step.fill) await tab.locator(step.fill.selector).first().fill(step.fill.value);",
          "      if (step.select) await tab.locator(step.select.selector).first().selectOption(step.select.value);",
          "      await sleep(step.waitMs ?? 220);",
          "      await snap();",
          "    }",
          "  } else {",
          "    // Default interactive walkthrough: cycle variants (up to 4) and toggle theme once if present.",
          '    const select = tab.locator("[data-cmux-card-select]");',
          "    if (await select.count()) {",
          "      const values = await select.evaluate((el) => Array.from(el.options).map((o) => o.value));",
          "      for (const value of values.slice(1, 4)) {",
          "        await select.selectOption(value);",
          "        await sleep(240);",
          "        await snap();",
          "      }",
          "      if (values[0]) {",
          "        await select.selectOption(values[0]);",
          "        await sleep(220);",
          "      }",
          "    }",
          '    const themeBtn = tab.locator("[data-cmux-card-btn]");',
          "    if (await themeBtn.count()) {",
          "      await themeBtn.click();",
          "      await sleep(240);",
          "      await snap();",
          "    }",
          "  }",
        ]
      : []),
    `  console.log(${JSON.stringify(FRAMES_PREFIX)} + JSON.stringify({ dir: frameDir, frames }));`,
    "  ({ count: frames.length });",
    "} finally {",
    "  await tab.close();",
    "}",
  ].join("\n");
}

function encodeMp4(framePaths: readonly string[], outPath: string, fps: number): void {
  if (framePaths.length === 0) throw new Error("No frames captured for --video.");
  const stageDir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-card-vid-"));
  try {
    // Repeat each keyframe cleanly if only a few discrete interaction states were captured so
    // every state lingers visibly in the chat's video player and side-by-side Compare viewer.
    const repeats = framePaths.length <= 6 ? Math.max(1, Math.round(fps * 1.1)) : 1;
    let index = 0;
    for (const frame of framePaths) {
      for (let r = 0; r < repeats; r += 1) {
        index += 1;
        const target = path.join(stageDir, `frame-${String(index).padStart(4, "0")}.png`);
        fs.copyFileSync(frame, target);
      }
    }
    fs.mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });
    execFileSync(
      "ffmpeg",
      [
        "-y",
        "-framerate",
        String(fps),
        "-i",
        path.join(stageDir, "frame-%04d.png"),
        "-vf",
        "scale=trunc(iw/2)*2:trunc(ih/2)*2",
        "-c:v",
        "libx264",
        "-pix_fmt",
        "yuv420p",
        "-movflags",
        "+faststart",
        path.resolve(outPath),
      ],
      { stdio: ["ignore", "ignore", "pipe"] },
    );
  } finally {
    fs.rmSync(stageDir, { recursive: true, force: true });
  }
}

async function runBrowserHostEval(browserHost: string, script: string, timeoutMs: number): Promise<string> {
  return new Promise<string>((resolve, reject) => {
    const proc = spawn(browserHost, ["eval", script], { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    proc.stdout.setEncoding("utf8");
    proc.stderr.setEncoding("utf8");
    proc.stdout.on("data", (chunk: string) => {
      stdout += chunk;
    });
    proc.stderr.on("data", (chunk: string) => {
      stderr += chunk;
    });
    const timer = setTimeout(() => {
      proc.kill();
      reject(new Error(`cmux-browser-host eval timed out after ${timeoutMs} ms`));
    }, timeoutMs);
    proc.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    proc.on("close", (code) => {
      clearTimeout(timer);
      if (code !== 0) {
        reject(new Error(`cmux-browser-host eval failed (exit ${code ?? "null"}): ${(stderr || stdout).trim()}`));
      } else {
        resolve(stdout);
      }
    });
  });
}

function startCardServer(html: string): Promise<{ port: number; close(): Promise<void> }> {
  return new Promise((resolve, reject) => {
    const server = http.createServer((_req, res) => {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
      res.end(html);
    });
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address() as AddressInfo;
      resolve({
        port: address.port,
        close: () => new Promise<void>((done) => server.close(() => done())),
      });
    });
  });
}

/** Captures screenshot and/or MP4 video from a self-contained gallery card HTML document. */
export async function captureGalleryCard(options: CaptureOptions): Promise<CaptureResult> {
  if (!options.screenshot && !options.video) {
    throw new Error("captureGalleryCard requires at least one of screenshot or video.");
  }
  const started = performance.now();
  const browserHost = findBrowserHostBinary();
  const server = await startCardServer(options.html);
  let capturedDir: string | undefined;
  try {
    const url = `http://127.0.0.1:${server.port}/card.html`;
    const script = buildCaptureScript({
      url,
      viewport: options.viewport,
      wantVideo: Boolean(options.video),
      steps: options.steps,
    });
    const stdout = await runBrowserHostEval(browserHost, script, options.timeoutMs ?? 45_000);
    const extracted = extractCapturedFrames(stdout);
    capturedDir = extracted.dir;
    const images = extracted.frames;
    if (images.length === 0) {
      throw new Error(`cmux-browser-host returned no frames:\n${stdout}`);
    }
    const result: CaptureResult = {
      frames: images.length,
      captureMs: Math.round(performance.now() - started),
    };
    if (options.screenshot) {
      const dest = path.resolve(options.screenshot);
      fs.mkdirSync(path.dirname(dest), { recursive: true });
      fs.copyFileSync(images[0]!, dest);
      result.screenshot = dest;
    }
    if (options.video) {
      const dest = path.resolve(options.video);
      encodeMp4(images, dest, options.fps ?? 10);
      result.video = dest;
    }
    result.captureMs = Math.round(performance.now() - started);
    return result;
  } finally {
    await server.close();
    if (capturedDir) fs.rmSync(capturedDir, { recursive: true, force: true });
  }
}
