// Records Steer on a queued message in the mock agent pane: a long turn runs, a steer is still on
// its way, two more messages wait in the queue, and Steer is pressed on the last one. Writes a
// video and a JSON trace of what the transcript and the queue showed after the press.
//   node scripts/agent-pane/steer-queued-video.mjs OUT_DIR LABEL
import fs from "node:fs";
import path from "node:path";
import { startDevServer, launchBrowser, stubMockBridge, settle } from "./mockLaunch.mjs";

const out = path.resolve(process.argv[2] ?? "/tmp/steer-video");
const label = process.argv[3] ?? "run";
fs.mkdirSync(out, { recursive: true });

const server = await startDevServer("vite.config.acpmux-pane.mjs");
const browser = await launchBrowser();
const context = await browser.newContext({
  viewport: { width: 720, height: 900 },
  recordVideo: { dir: out, size: { width: 720, height: 900 } },
});
const page = await context.newPage();
page.on("pageerror", (error) => console.error("pageerror", error.message));
page.on("console", (message) => {
  if (message.text().includes("steer-debug")) console.log(message.text());
});
await stubMockBridge(page, {
  globals: {
    cmuxAcpmuxMockStepMs: 600,
  },
  ready: { newSession: true },
});
// A cold dev server compiles the whole pane on the first load.
await page.goto(new URL("?mock", server.url).toString(), { waitUntil: "load", timeout: 300_000 });
const field = page.locator('[contenteditable="true"], textarea').first();
try {
  await field.waitFor({ timeout: 120_000 });
} catch (error) {
  await page.screenshot({ path: path.join(out, `${label}-no-composer.png`) });
  throw error;
}
await settle(page);

const send = async (text, key = "Enter") => {
  await page.waitForTimeout(150);
  await field.click();
  await page.keyboard.type(text, { delay: 15 });
  await page.keyboard.press(key);
  await page.waitForTimeout(500);
};
await send("Write a long plan for the build fix");
// The turn runs; from here acpmux is slow to take each send (as under Leo's 429 storm), so a send
// made while one is on its way waits in the pane's own queue behind it.
await page.waitForTimeout(1500);
await page.evaluate(() =>
  Object.assign(window, { cmuxAcpmuxMockSlowMethod: "session/prompt", cmuxAcpmuxMockSlowMs: 9000 }),
);
await send("Queued two: all of it");
await send("Queued three: steer me now");
await page.waitForTimeout(800);

const snap = async (when) => {
  const s = await page.evaluate(() => {
    const queue = [...document.querySelectorAll(".acpmux-queued")].map(
      (n) => `${n.getAttribute("data-prompt-id")}: ${n.innerText.trim().replace(/\n/g, " | ")}`,
    );
    const body = document.querySelector(".acpmux-scroll")?.innerText ?? "";
    const count = (t) => body.split(t).length - 1;
    return {
      sent: [...document.querySelectorAll(".acpmux-scroll [class*='user' i]")]
        .map((n) => n.innerText.trim())
        .filter(Boolean)
        .slice(-6),
      queue,
      transcriptCount: { two: count("Queued two: all of it"), three: count("Queued three: steer me now") },
    };
  });
  await page.screenshot({ path: path.join(out, `${label}-${when}.png`) });
  return { when, ...s };
};
const trace = [await snap("before-press")];
const row = page.locator(".acpmux-queued", { hasText: "Queued three" }).first();
await row.waitFor({ timeout: 30_000 });
// The row as it waits in the queue, then the press.
await page.waitForTimeout(600);
trace.push(await snap("queued"));
await row.hover();
await settle(page);
const steer = row.locator(".acpmux-queued-steer").first();
const hasSteer = (await steer.count()) > 0;
if (hasSteer) await steer.click();
trace.push({ pressed: hasSteer });
await page.waitForTimeout(700);
trace.push(await snap("after-press"));
await page.waitForTimeout(3000);
trace.push(await snap("mid"));
await page.waitForTimeout(14000);
trace.push(await snap("settled"));
fs.writeFileSync(path.join(out, `${label}-trace.json`), JSON.stringify(trace, null, 2));
console.log(JSON.stringify(trace, null, 2));
const video = page.video();
await context.close();
if (video) fs.renameSync(await video.path(), path.join(out, `${label}.webm`));
await browser.close();
await server.close();
