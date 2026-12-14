// Evidence for cmux#81400: the composer's growth under a short reply, recorded and traced per frame.
// Same mock chat as test/composer-moves-as-one-browser.test.ts (14 history paragraphs, a short question, a
// short answer, so the transcript keeps empty room under the latest turn). Writes into $FAST_CHECKS_OUT/$LABEL:
// video.webm (Chromium's screencast), trace.json (per painted frame: the latest reply row's top, the composer's
// top) and chart.png (that trace drawn). A red guide line marks where the reply row rests before the edits.
import { mkdirSync, readdirSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";
import { chromium, type Page } from "playwright";

const label = process.env.LABEL ?? "run";
const out = path.join(process.env.FAST_CHECKS_OUT ?? "/tmp/composer-motion", label);
mkdirSync(out, { recursive: true });
const webviews = path.resolve(import.meta.dir, "..");
const SESSION = "0190a000-0000-7000-8000-0000000000d8";
const summary = () => ({
  sessionId: SESSION, cwd: "/home/dev/sun", title: "Dock", harness: "claude", family: "claude", status: "idle",
  steering: true, queuePaused: false, queued: 0, queue: [], turnCount: 1, updatedAt: Date.now(),
});
type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
let events: Event[] = [];
const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
  const event = { sessionId: SESSION, seq: events.length + 1, at: Date.now(), dir, kind, msg };
  events.push(event);
  return event;
};
const chunk = (text: string) => ({
  method: "session/update",
  params: { sessionId: "agent-1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
});
record("mux", "user_message", { text: "Fill the view", promptId: "p-0" });
record("mux", "turn_started", {});
for (let index = 0; index < 14; index++)
  record("in", "agent_message_chunk", chunk(`History paragraph ${index}. Words that fill the view.\n\n`));
record("mux", "turn_result", { status: "completed" });
const opened = events.length;
let socket: { send(data: string): void } | undefined;
function answer(method: string, params: Record<string, unknown> | undefined): unknown {
  switch (method) {
    case "initialize":
      return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
    case "_acpmux/watch":
      return { sessions: [summary()] };
    case "_acpmux/attach":
      return { session: summary(), lastSeq: opened, events: events.slice(0, opened) };
    case "_acpmux/events":
      return { events: [], hasMore: false, lastSeq: events.length };
    case "_acpmux/process/list":
      return { processes: [] };
    case "session/prompt": {
      const prompt = (params?.prompt as { type: string; text?: string }[] | undefined) ?? [];
      const text = prompt.map((block) => block.text ?? "").join("");
      const meta = params?._meta as { acpmux?: { promptId?: string } } | undefined;
      const promptId = meta?.acpmux?.promptId ?? `p-${events.length}`;
      setTimeout(() => {
        const event = record("mux", "user_message", { text, promptId });
        socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
      }, 60);
      return { stopReason: "end_turn" };
    }
    default:
      return null;
  }
}
const daemon = Bun.serve({
  port: 0, hostname: "127.0.0.1",
  fetch(request, server) {
    return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
  },
  websocket: {
    message(ws, raw) {
      const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, unknown> };
      if (message.method === "_acpmux/attach") socket = ws;
      if (message.id !== undefined)
        ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }));
    },
  },
});
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1", strictPort: false }, logLevel: "error",
});
await vite.listen();
const { port } = vite.httpServer!.address() as { port: number };
const browser = await chromium.launch({ headless: true });
// Warm: a cold vite transforms thousands of modules; the first load is not recorded.
{
  const warm = await browser.newPage();
  await warm.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&session=${SESSION}`, { timeout: 600_000 });
  await warm.getByText("History paragraph 13.").waitFor({ timeout: 600_000 });
  await warm.close();
}
const context = await browser.newContext({
  viewport: { width: 900, height: 640 }, deviceScaleFactor: 1,
  recordVideo: { dir: out, size: { width: 900, height: 640 } },
});
const page: Page = await context.newPage();
await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&session=${SESSION}`);
await page.getByText("History paragraph 13.").waitFor({ timeout: 120_000 });
await page.waitForTimeout(600);
await page.locator(".acpmux-composer-box .ProseMirror").first().click();
await page.keyboard.type("Short question", { delay: 5 });
await page.keyboard.press("Enter");
await page.locator(".cv-user__bubble", { hasText: "Short question" }).first().waitFor({ timeout: 30_000 });
for (const [kind, msg] of [
  ["turn_started", {}],
  ["agent_message_chunk", chunk("Short answer.")],
  ["turn_result", { status: "completed" }],
] as [string, Record<string, unknown>][]) {
  const event = record(kind === "agent_message_chunk" ? "in" : "mux", kind, msg);
  socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
}
await page.getByText("Short answer.").waitFor();
await page.waitForTimeout(1500);
await page.locator(".acpmux-composer-box .ProseMirror").first().click();
// The guide line and the sampler: the row holding "Short answer." is the one his recording watched.
await page.evaluate((tag) => {
  const w = window as unknown as { __log: { t: number; row: number | null; composer: number | null }[]; __run: boolean };
  const rowOf = () => {
    const text = [...document.querySelectorAll<HTMLElement>(".acpmux-scroll *")].find(
      (el) => el.childElementCount === 0 && el.textContent?.trim() === "Short answer.",
    );
    return text ? text.getBoundingClientRect().top : null;
  };
  const rest = rowOf() ?? 0;
  const guide = document.createElement("div");
  guide.style.cssText = `position:fixed;left:0;right:0;top:${rest}px;height:0;border-top:2px solid #e11;z-index:99999;pointer-events:none`;
  const badge = document.createElement("div");
  badge.textContent = tag;
  badge.style.cssText = "position:fixed;right:8px;top:8px;padding:4px 10px;font:600 16px system-ui;color:#fff;background:#e11;border-radius:6px;z-index:99999;pointer-events:none";
  document.body.append(guide, badge);
  w.__log = [];
  w.__run = true;
  const tick = (time: number) => {
    const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
    w.__log.push({ t: time, row: rowOf(), composer: box ? box.getBoundingClientRect().top : null });
    if (w.__run) requestAnimationFrame(tick);
  };
  requestAnimationFrame(tick);
}, label === "before" ? "BEFORE (without #81400)" : "AFTER (with #81400)");
await page.waitForTimeout(800);
for (const line of ["One", "Two", "Three"]) {
  await page.keyboard.press("Shift+Enter");
  await page.keyboard.type(line, { delay: 5 });
  await page.waitForTimeout(700);
}
for (const line of ["Three", "Two", "One"]) {
  for (let k = 0; k <= line.length; k++) await page.keyboard.press("Backspace");
  await page.waitForTimeout(700);
}
await page.waitForTimeout(500);
const log = await page.evaluate(() => {
  const w = window as unknown as { __log: { t: number; row: number | null; composer: number | null }[]; __run: boolean };
  w.__run = false;
  return w.__log;
});
const video = page.video();
await context.close();
if (video) renameSync(await video.path(), path.join(out, "video.webm"));
// Reversals of the reply row: a move up then down (or down then up) of more than a pixel.
let reversals = 0;
let direction = 0;
let travel = 0;
const rows = log.map((f) => f.row).filter((v): v is number => v !== null);
for (let i = 1; i < rows.length; i++) {
  const step = rows[i]! - rows[i - 1]!;
  if (Math.abs(step) < 0.25) continue;
  travel += Math.abs(step);
  const now = Math.sign(step);
  if (direction && now !== direction) reversals++;
  direction = now;
}
const rest = rows[0] ?? 0;
const summaryLine = {
  label, frames: log.length, reversals, rowTravelPx: Math.round(travel * 10) / 10,
  highestRisePx: Math.round((rest - Math.min(...rows)) * 10) / 10,
};
writeFileSync(path.join(out, "trace.json"), JSON.stringify({ summary: summaryLine, log }, null, 1));
console.log(`COMPOSER_MOTION ${JSON.stringify(summaryLine)}`);
// The chart: the reply row's offset from its resting place, per painted frame, over the six edits.
const t0 = log[0]?.t ?? 0;
const tEnd = log.at(-1)?.t ?? 1;
const W = 1200, H = 420, pad = 50;
const ys = log.map((f) => (f.row === null ? 0 : rest - f.row));
const yMax = Math.max(30, ...ys.map(Math.abs)) * 1.15;
const x = (t: number) => pad + ((t - t0) / Math.max(1, tEnd - t0)) * (W - 2 * pad);
const y = (v: number) => H / 2 - (v / yMax) * (H / 2 - pad);
const points = log.map((f, i) => `${x(f.t).toFixed(1)},${y(ys[i]!).toFixed(1)}`).join(" ");
const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="${W}" height="${H}" style="background:#fff;font:14px system-ui">
<line x1="${pad}" x2="${W - pad}" y1="${y(0)}" y2="${y(0)}" stroke="#e11" stroke-width="2"/>
<text x="${pad}" y="${y(0) - 6}" fill="#e11">where the reply row rests</text>
<polyline fill="none" stroke="#1557d0" stroke-width="2.5" points="${points}"/>
<text x="${pad}" y="28" font-size="20" font-weight="600">${label === "before" ? "BEFORE (without #81400)" : "AFTER (with #81400)"}: the latest reply row, every painted frame</text>
<text x="${pad}" y="${H - 14}">3 lines typed, then 3 deleted (${Math.round(tEnd - t0)} ms). Up = the row rose. Direction reversals: ${reversals}; total travel ${summaryLine.rowTravelPx} px.</text>
<text x="${W - pad}" y="${y(yMax / 1.15) + 14}" text-anchor="end" fill="#666">+${Math.round(yMax / 1.15)} px</text>
</svg>`;
const chart = await browser.newPage({ viewport: { width: W, height: H } });
await chart.setContent(`<html><body style="margin:0">${svg}</body></html>`);
await chart.screenshot({ path: path.join(out, "chart.png") });
await browser.close();
await vite.close();
daemon.stop(true);
console.log(readdirSync(out).join(" "));
process.exit(0);
