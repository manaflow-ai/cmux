set -euo pipefail
printf "Candidate source %s, tree %s\n" "$(git rev-parse HEAD)" "$(git rev-parse HEAD^{tree})"
git rm -r --cached --quiet -- "$1"
test "$(git write-tree)" = 693ae765f397362cd86d96e0cb0baf2c4acfa323
scratch="$(mktemp -d)"
for variant in candidate png baseline; do
  if [ "$variant" = png ]; then
    git apply "$1/candidate-to-png.patch"
  elif [ "$variant" = baseline ]; then
    git apply "$1/png-to-baseline.patch"
  fi
  bash scripts/cmux-next/build-pages-web.sh --out "$scratch/$variant" >"$scratch/$variant-build.log" 2>&1 || { tail -80 "$scratch/$variant-build.log"; exit 1; }
done
python3 - "$scratch" <<'PACKAGED_SIZES'
from pathlib import Path
import sys
root = Path(sys.argv[1])
for variant in ("baseline", "png", "candidate"):
    files = [item for item in (root / variant).rglob("*") if item.is_file()]
    print(f"PACKAGED_PAGES {variant}: {sum(item.stat().st_size for item in files):,} bytes")
PACKAGED_SIZES
cat > webviews/onboarding-startup-measure.ts <<'ONBOARDING_MEASUREMENT'
import { chromium, webkit } from "./bench/browsers";
import { resolve } from "node:path";
import { mkdirSync } from "node:fs";
import { inflateRawSync } from "node:zlib";
const out = process.env.FAST_CHECKS_OUT;
if (out) mkdirSync(out, { recursive: true });
const server = Bun.serve({
  port: 0,
  async fetch(req) {
    const url = new URL(req.url);
    const path = resolve(process.argv[2], "." + url.pathname);
    const file = Bun.file(path);
    if (await file.exists()) return new Response(file);
    const packed = Bun.file(path + ".deflate");
    if (!(await packed.exists())) return new Response("Not found", { status: 404 });
    return new Response(inflateRawSync(await packed.bytes()), {
      headers: { "content-type": path.endsWith(".js") ? "text/javascript" : "text/css" }
    });
  },
});
const init = () => {
  const state = {
    immersive: true, surface: "overlay", stage: "Splash", stageIndex: 0, isExpandingFromSplash: false,
    splashRealWindowReady: true, splashAudioReady: true, beat: 0, tourCounter: "", tourTitle: "", tourSubtitle: "",
    tourInteractiveComplete: false, tourAutoAdvance: false, isCurrentBeatGated: false, nudgeToken: 0, isMuted: true,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 }, showcaseRect: { x: 0, y: 0, width: 1000, height: 600 },
    splashWindowRect: { x: 160, y: 90, width: 1000, height: 620 }, memberName: "EXPLORER", detectedAgentCount: 0,
    agentsLoaded: false, agents: [], launchAtLogin: false, accessibilityGranted: false, screenRecordingGranted: false,
    allPermissionsGranted: false, workStyle: "gui", density: "default", densities: [], backgrounds: [], cues: [],
  };
  window.__onboardingTimes = {};
  window.__onboardingPersonalize = () => window.__cmuxPageReceive({
    t: "ev", sub: 101, seq: 1, data: { ...state, stage: "Personalize", stageIndex: 5 }
  });
  window.webkit = { messageHandlers: { cmuxPage: { postMessage: async (request) => {
    if (request.params?.action === "splashIntroMounted") {
      window.__onboardingTimes.mount = performance.now();
      requestAnimationFrame(() => requestAnimationFrame(() => { window.__onboardingTimes.paint = performance.now(); }));
    }
    return { t: "ok", id: request.id, value: request.t === "sub" ? { sub: request.stream === "cmux.onboarding.changed" ? 101 : request.id } : request.op === "cmux.onboarding.state" ? state : {} };
  } } } };
};
try {
  for (const [engine, type] of [["chromium-6x", chromium], ["webkit", webkit]]) {
    const browser = await type.launch({ headless: true });
    try {
      const measurements = { baseline: [], candidate: [] };
      for (let round = 0; round < 12; round++) {
        for (const variant of round % 2 ? ["baseline", "candidate"] : ["candidate", "baseline"]) {
          const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
          const errors = [];
          page.on("pageerror", error => errors.push(error.message));
          if (engine === "chromium-6x") {
            const cdp = await page.context().newCDPSession(page);
            await cdp.send("Emulation.setCPUThrottlingRate", { rate: 6 });
          }
          await page.addInitScript(init);
          await page.goto(new URL(variant + "/onboarding/index.html", server.url).href);
          await page.waitForFunction(() => typeof window.__onboardingTimes?.paint === "number");
          const stamp = await page.evaluate(() => window.__onboardingTimes);
          if (round >= 2) measurements[variant].push(stamp);
          if (round === 0) {
            if (out) await page.screenshot({ path: out + "/" + engine + "-" + variant + "-splash.png" });
            await page.evaluate(() => window.__onboardingPersonalize());
            await page.waitForFunction(() => {
              const images = [...document.querySelectorAll(".imm-wf-real-img")];
              return images.length === 2 && images.every(img => img.complete && img.naturalWidth > 0);
            });
            if (out) await page.screenshot({ path: out + "/" + engine + "-" + variant + "-personalize.png" });
          }
          if (errors.length) throw new Error(variant + " " + errors.join("; "));
          await page.close();
        }
      }
      const p50 = values => values.sort((a, b) => a - b)[Math.floor(values.length / 2)];
      console.log(JSON.stringify({ engine, measurements, medians: Object.fromEntries(Object.entries(measurements).map(([v, m]) => [v, {
        mount: p50(m.map(sample => sample.mount)), paint: p50(m.map(sample => sample.paint)),
      }])) }));
      const legacy = await browser.newPage();
      await legacy.goto(new URL("candidate/onboarding/index.html?mock=agents", server.url).href);
      await legacy.locator('.onb-scaffold[data-step="agents"]').waitFor();
      await legacy.close();
      console.log(engine + " classic mock rendered");
    } finally { await browser.close(); }
  }
} finally { server.stop(); }
ONBOARDING_MEASUREMENT
cd webviews
bun onboarding-startup-measure.ts "$scratch"
