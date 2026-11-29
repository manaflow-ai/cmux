// Probe (not a test): log every quiet-row fit change while the real pane (?mock) loads and opens chats.
import path from "node:path";
import { chromium } from "playwright";
import { warmViteServer } from "./support/warmDevServer";

const width = Number(process.argv[2] ?? 700);
const webviews = path.resolve(import.meta.dir, "..");
const { createServer } = await import("vite");
const vite = await createServer({
  configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
  server: { port: 0, host: "127.0.0.1", strictPort: false },
  logLevel: "error",
});
await vite.listen();
await warmViteServer(vite, "/?mock");
const browser = await chromium.launch({ headless: true });
const page = await browser.newPage({ viewport: { width, height: 700 }, ...(process.env.RM ? { reducedMotion: "reduce" as const } : {}) });
await page.addInitScript(() => {
  const t0 = performance.now();
  (window as any).__fit = [];
  const log = (what: string, bar: Element) => {
    const el = bar as HTMLElement;
    const items = [...el.querySelectorAll<HTMLElement>(".acpmux-picker-button, .acpmux-context-ring, .acpmux-mode, .acpmux-model")]
      .slice(0, 8)
      .map((n) => `${n.className.split(" ")[0]}:${Math.round(n.getBoundingClientRect().width)}:${(n.textContent ?? "").trim().slice(0, 24)}`);
    (window as any).__fit.push({
      t: Math.round(performance.now() - t0),
      what,
      cls: el.className,
      look: el.dataset.footerLook,
      extra: el.dataset.fitExtra,
      model: el.dataset.fitModel,
      effort: el.dataset.fitEffort,
      access: el.dataset.fitAccess,
      cw: el.clientWidth,
      items,
    });
  };
  new MutationObserver((records) => {
    for (const r of records) {
      const el = r.target as HTMLElement;
      if (r.type === "attributes" && el.classList?.contains("acpmux-composer-bar")) log(r.attributeName!, el);
      if (r.type === "childList")
        for (const n of r.addedNodes)
          if (n instanceof HTMLElement) for (const bar of [n, ...n.querySelectorAll(".acpmux-composer-bar")]) if (bar.classList?.contains("acpmux-composer-bar")) log("mount", bar);
    }
  }).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: ["data-fit-extra", "data-fit-model", "data-fit-effort", "data-fit-access", "data-footer-look"] });
});
const { port } = vite.httpServer!.address() as { port: number };
await page.goto(`http://127.0.0.1:${port}/?mock`);
await page.waitForFunction(() => "cmuxAcpmuxDebug" in window, null, { timeout: 60_000 });
await page.evaluate(() => (window as any).cmuxAcpmuxComposer?.({ plainFooter: true }));
await page.waitForTimeout(1500);
if (process.argv[3] === "est") {
  await page.setViewportSize({ width: Number(process.argv[4] ?? 470), height: 700 });
  await page.waitForTimeout(300);
  const r = await page.evaluate(async () => {
    const fit = await import(/* @vite-ignore */ "/composerRowFit.ts");
    const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
    const px = (v: string) => parseFloat(v) || 0;
    const UNITS = ["access", "effort", "mic", "model"];
    const shows = (part: Element, forms: any) => { const u = part.getAttribute("data-fit-part")!; if (!UNITS.includes(u)) return true; return (part.getAttribute("data-fit-forms") ?? "").split(/\s+/).includes(forms[u]); };
    const inRow = (part: Element) => { const s = getComputedStyle(part); return s.position !== "absolute" && s.visibility !== "hidden" && s.display !== "none"; };
    const items = (c: Element): HTMLElement[] => [...c.children].flatMap((ch) => { const s = getComputedStyle(ch); if (s.display === "contents") return items(ch); return s.display === "none" || s.position === "absolute" ? [] : [ch as HTMLElement]; });
    const log: string[] = [];
    const widthAt = (el: HTMLElement, then: any): number => {
      if (el.classList.contains("acpmux-chips")) return row(el, then);
      let w = el.getBoundingClientRect().width;
      for (const part of el.querySelectorAll("[data-fit-part]")) {
        const before = inRow(part); if (before === shows(part, then)) continue;
        const parent = part.parentElement;
        const taken = part.getBoundingClientRect().width + (parent ? px(getComputedStyle(parent).columnGap) : 0);
        log.push(`${before ? "-" : "+"}${part.className}[${part.getAttribute("data-fit-forms")}] ${taken.toFixed(1)} disp=${getComputedStyle(part).display}`);
        w += before ? -taken : taken;
      }
      return w;
    };
    const row = (c: HTMLElement, then: any): number => { const ch = items(c); const gap = px(getComputedStyle(c).columnGap); return ch.reduce((s, x) => s + widthAt(x, then), 0) + gap * Math.max(0, ch.length - 1); };
    const force = (s: number) => { const forms = fit.fitForms(Number.POSITIVE_INFINITY, s); if (s) bar.dataset.fitExtra = String(s); else delete bar.dataset.fitExtra; for (const u of UNITS) { if (forms[u] === "full") bar.removeAttribute(`data-fit-${u}`); else bar.setAttribute(`data-fit-${u}`, forms[u]); } };
    const out: string[] = [];
    const real: number[] = [];
    for (let s = 0; s <= 4; s++) { force(s); real.push(row(bar, fit.fitForms(Number.POSITIVE_INFINITY, s))); }
    out.push(`cw=${bar.clientWidth} real(0..4)=${real.map((x) => x.toFixed(1)).join(",")}`);
    for (let s = 0; s <= 4; s++) {
      force(s);
      for (let t = 0; t <= 4; t++) {
        log.length = 0;
        const e = row(bar, fit.fitForms(Number.POSITIVE_INFINITY, t));
        if (Math.abs(e - real[t]) > 0.6) out.push(`from ${s} est(${t})=${e.toFixed(1)} real=${real[t].toFixed(1)} adj: ${log.join(" | ")}`);
      }
    }
    return out.join("\n");
  });
  console.log(r);
  for (const st of process.argv[5] ? [0, 1, 2] : []) {
    const info = await page.evaluate(async (st) => {
      const fit = await import(/* @vite-ignore */ "/composerRowFit.ts");
      const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
      const forms = fit.fitForms(Number.POSITIVE_INFINITY, st);
      if (st) bar.dataset.fitExtra = String(st); else delete bar.dataset.fitExtra;
      for (const u of ["access", "effort", "mic", "model"]) { if (forms[u] === "full") bar.removeAttribute(`data-fit-${u}`); else bar.setAttribute(`data-fit-${u}`, forms[u]); }
      const btn = bar.querySelector<HTMLElement>(".acpmux-model .acpmux-picker-button")!;
      const cs = getComputedStyle(btn);
      const kids = [...btn.querySelectorAll<HTMLElement>("*")].map((k) => { const s = getComputedStyle(k); return `${k.className}|tr=${s.transitionProperty}/${s.transitionDuration}/${s.transitionDelay}|an=${s.animationName}/${s.animationDuration}|${s.display}|${s.position}|${s.visibility}|w${Math.round(k.getBoundingClientRect().width)}|x${Math.round(k.getBoundingClientRect().left)}`; });
      const item = bar.querySelector<HTMLElement>(".acpmux-picker.acpmux-model")!;
      const ics = getComputedStyle(item);
      const itemInfo = `ITEM style="${item.getAttribute("style")}" attrs=${[...item.attributes].map((a) => a.name + "=" + a.value.slice(0, 40)).join(" ")} display=${ics.display} minW=${ics.minWidth} w=${ics.width} flex=${ics.flex} gtc=${ics.gridTemplateColumns} rect=${item.getBoundingClientRect().width} children=${[...item.children].map((c) => c.tagName + "." + c.className + ":" + Math.round(c.getBoundingClientRect().width)).join(",")}`;
      const flat = (c: Element, d = 0): string[] => [...c.children].flatMap((ch) => { const s = getComputedStyle(ch); const tag = `${"  ".repeat(d)}${(ch as HTMLElement).className.toString().split(" ").slice(0, 3).join(".")}|${s.display}|${s.position}|grow=${s.flexGrow}|shrink=${s.flexShrink}|basis=${s.flexBasis}|minW=${s.minWidth}|w${ch.getBoundingClientRect().width.toFixed(1)}|m=${s.marginInlineStart}/${s.marginInlineEnd}`; return s.display === "contents" || (ch as HTMLElement).classList.contains("acpmux-chips") ? [tag, ...flat(ch, d + 1)] : [tag]; });
      return `cw=${bar.clientWidth}\n TOP\n  ${flat(bar).join("\n  ")}\n` + itemInfo + `\n btn display=${cs.display} grid=${cs.gridTemplateColumns} minW=${cs.minWidth} w=${btn.getBoundingClientRect().width} wrapper=${getComputedStyle(btn.parentElement!).display}\n  ${kids.join("\n  ")}`;
    }, st);
    console.log(`STEP ${st}: ${info}`);
    await page.locator(".acpmux-composer-foot").screenshot({ path: `/tmp/a018/forced-${st}.png` });
  }
  process.exit(0);
}
if (process.argv[3] === "fixed") {
  for (let w = 470; w >= 380; w -= 1) {
    await page.setViewportSize({ width: w, height: 700 });
    await page.waitForTimeout(50);
    const r = await page.evaluate(async () => {
      const fit = await import(/* @vite-ignore */ "/composerRowFit.ts");
      const bar = document.querySelector<HTMLElement>(".acpmux-composer-foot")!;
      const force = (s: number) => {
        const forms = fit.fitForms(Number.POSITIVE_INFINITY, s);
        if (s) bar.dataset.fitExtra = String(s); else delete bar.dataset.fitExtra;
        for (const u of ["access", "effort", "mic", "model"]) {
          if (forms[u] === "full") bar.removeAttribute(`data-fit-${u}`); else bar.setAttribute(`data-fit-${u}`, forms[u]);
        }
      };
      const orig = bar.dataset.fitExtra ?? "0";
      const out: number[] = [];
      for (let s = 0; s <= 4; s++) { force(s); out.push(fit.rowStep(bar)); }
      force(Number(orig));
      return `${bar.clientWidth} now=${orig} from0..4->${out.join(",")}`;
    });
    console.log("fixed", w, r);
  }
  process.exit(0);
}
if (process.argv[3] === "sweep") {
  for (let w = 460; w >= 360; w -= 2) {
    await page.setViewportSize({ width: w, height: 700 });
    await page.waitForTimeout(60);
    const r = await page.evaluate(() => { const b = document.querySelector<HTMLElement>(".acpmux-composer-foot"); return b ? `${b.clientWidth} extra=${b.dataset.fitExtra ?? 0}` : "none"; });
    console.log("sweep", w, r);
  }
  process.exit(0);
}
const seeded = await page.evaluate(() => (window as any).cmuxAcpmuxDebug.loadSeed(120));
console.log("seed", JSON.stringify(seeded).slice(0, 200));
await page.waitForTimeout(3000);
const state = await page.evaluate(() => (window as any).cmuxAcpmuxDebug.chatState());
console.log("state", JSON.stringify(state).slice(0, 600));
const ids: string[] = (state?.sessions ?? []).map((s: any) => s.sessionId ?? s.id).filter(Boolean);
for (const id of ids.slice(0, 4)) {
  await page.evaluate((id) => (window as any).__fit.push({ t: -1, what: `select ${id}` }), id);
  await page.evaluate((id) => (window as any).cmuxAcpmuxDebug.selectSession(id), id);
  await page.waitForTimeout(2000);
}
await page.screenshot({ path: `/tmp/a018/probe-${width}.png` });
const fit = await page.evaluate(() => (window as any).__fit);
for (const f of fit) console.log(JSON.stringify(f));
await browser.close();
await vite.close();
process.exit(0);
