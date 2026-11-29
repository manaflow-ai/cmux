// Temporary: per-frame trace of the latest-send transition (not committed).
import { analyzeMotion } from "./support/motionContract";
const { recordings } = JSON.parse(await Bun.file(process.argv[2]!).text());
for (const { engine, scenario, recording } of recordings) {
  if (scenario !== "latest" || engine !== "chromium") continue;
  const frames = recording.frames;
  const end = frames.findIndex((f: any) => f.marks.includes("thinking"));
  const r = analyzeMotion(recording, { from: 0, to: end });
  console.log("DUMP frames", frames.length, "end", end, "skew", r.startSkew);
  console.log("DUMP starts", JSON.stringify(r.elements.map((e: any) => [e.key.slice(0, 24), e.start, e.end, e.net, e.runs])));
  const upto = end > 0 ? end : frames.length;
  const all = new Set<string>();
  for (const f of frames.slice(0, upto)) for (const k of Object.keys(f.els)) all.add(k);
  const keys = [...all].filter((k) => /date-local|row:local|worked-local|thinking-live|summary-160|user-157|composer/.test(k));
  for (const k of keys) console.log("DUMP came", k.slice(0, 30), frames.findIndex((f: any) => f.els[k]));
  // Raw first frame where any traced key appears, disappears or moves.
  let change = -1;
  for (let i = 1; i < upto && change < 0; i++)
    for (const k of keys) {
      const a = frames[i - 1].els[k];
      const b = frames[i].els[k];
      if (!a !== !b || (a && b && Math.abs(a.top - b.top) > 0.5)) {
        change = i;
        break;
      }
    }
  console.log("DUMP firstchange", change);
  for (let i = Math.max(0, change - 2); i < Math.min(upto, change + 7); i++) {
    const f = frames[i];
    console.log("DUMP f" + i, Math.round(f.t), "st", Math.round(f.scrollTop), keys.map((k) => `${k.slice(0, 14)}=${f.els[k] ? f.els[k].top.toFixed(1) + "/" + f.els[k].height.toFixed(1) : "-"}`).join(" "), "fe", Math.round(f.fromEnd), "DOM", f.els.__dom, "DBG", f.els.__dbg, (f.marks ?? []).join(","));
  }
  for (const a of recording.animations.filter((a: any) => a.frame < upto)) console.log("DUMP anim", JSON.stringify(a));
}
