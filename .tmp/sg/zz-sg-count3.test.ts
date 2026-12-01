import { test } from "bun:test";
import { FakeDaemon, chatReopen } from "../bench/stateGrowth";
const orig = FakeDaemon.prototype.answer;
const kt = new Map<string, { n: number; ev: number }>();
FakeDaemon.prototype.answer = function (method: string, params: any) {
  const r: any = orig.call(this, method, params);
  if (method === "_acpmux/events") {
    const s = String(params.sessionId);
    const k = `${params.promptIndex ? "prompt " : ""}kinds=${params.kinds ?? "-"} before=${params.beforeSeq !== undefined} after=${params.afterSeq !== undefined} max=${params.maxBytes ?? "-"} lim=${params.limit ?? "-"} sess=${s === "chat-shown" ? s : "chat-N"} more=${r.more}`;
    const t = kt.get(k) ?? { n: 0, ev: 0 }; t.n++; t.ev += r.events.length; kt.set(k, t);
  }
  return r;
};
test("c", async () => {
  await chatReopen({ scale: "small" });
  console.log([...kt].sort((a, b) => b[1].n - a[1].n).map(([k, v]) => `${v.n} ev=${v.ev} ${k}`).join("\n"));
}, 200000);
