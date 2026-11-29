// Temporary: per-frame trace of the latest "message" transition (not committed).
import { analyzeMotion } from "./support/motionContract";
const { recordings } = JSON.parse(await Bun.file(process.argv[2]!).text());
for (const { engine, scenario, recording } of recordings) {
  if (scenario !== "latest" || engine !== "chromium") continue;
  const frames = recording.frames;
  const from = frames.findIndex((f: any) => f.marks.includes("message"));
  const to = frames.findIndex((f: any) => f.marks.includes("end"));
  const r = analyzeMotion(recording, { from, to });
  console.log("DUMP frames", frames.length, "from", from, "to", to, "settle", r.settleMs, r.slowest);
  console.log("DUMP starts", JSON.stringify(r.elements.map((e: any) => [e.key.slice(0, 28), e.start, e.end, e.net, e.runs])));
  const all = new Set<string>();
  for (const f of frames.slice(from, to)) for (const k of Object.keys(f.els)) if (!k.startsWith("__")) all.add(k);
  const keys = [...all];
  for (const k of keys) console.log("DUMP came", k.slice(0, 30), frames.findIndex((f: any, i: number) => i >= from && f.els[k]));
  for (let i = from; i < Math.min(to, from + 40); i++) {
    const f = frames[i];
    console.log(
      "DUMP f" + i,
      Math.round(f.t),
      "st",
      Math.round(f.scrollTop),
      keys.map((k) => `${k.slice(4, 18)}=${f.els[k] ? f.els[k].top.toFixed(1) + "/" + f.els[k].height.toFixed(1) + (f.els[k].opacity != null ? "o" + Number(f.els[k].opacity).toFixed(2) : "") : "-"}`).join(" "),
      "fe",
      Math.round(f.fromEnd),
      (f.marks ?? []).join(","),
    );
  }
  for (const a of recording.animations.filter((a: any) => a.frame >= from && a.frame < to)) console.log("DUMP anim", JSON.stringify(a));
}
