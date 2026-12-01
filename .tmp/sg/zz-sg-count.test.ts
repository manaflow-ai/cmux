import { FakeDaemon, chatReopen } from "../bench/stateGrowth";
const orig = FakeDaemon.prototype.answer;
const tally = new Map<string, { n: number; events: number; bytes: number }>();
FakeDaemon.prototype.answer = function (method: string, params: any) {
  const r: any = orig.call(this, method, params);
  const t = tally.get(method) ?? { n: 0, events: 0, bytes: 0 };
  t.n++; t.events += r?.events?.length ?? 0; t.bytes += JSON.stringify(r ?? null).length;
  tally.set(method, t);
  if (method === "_acpmux/events" && t.n <= 3) console.log("events params", JSON.stringify(params));
  return r;
};
import { test } from "bun:test";
test("c", async () => { const g = await chatReopen({ scale: "small" });
console.log(g.ops, g.ms.toFixed(0), [...tally].map(([k, v]) => `${k} n=${v.n} ev=${v.events} MB=${(v.bytes/1e6).toFixed(1)}`).join("\n")); }, 200000);
