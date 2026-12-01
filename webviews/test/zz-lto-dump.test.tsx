import { test } from "bun:test";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
const START = Date.UTC(2026, 10, 21, 5, 40, 0);
const row = (id: string, kind: string, s: number, extra: any = {}) => ({ id, kind, version: 1, at: START + s * 1000, ...extra });
const shell = (id: string, command: string, status = "completed") => ({ kind: "tool", text: "", tool: { id, title: command, kind: "execute", status, command } });
test("dump", () => {
  globalThis.cmuxExperiments = { "live-turn-work": "open" } as any;
  const prompt = row("u-0", "user", 0, { text: "q" });
  const firstRun = row("t-1", "activity", 1, { items: [shell("t-1-0", "rg a"), shell("t-1-1", "git status")] });
  const reply = row("a-1", "assistant", 60, { text: "r" });
  const secondRun = row("t-2", "activity", 61, { items: [shell("t-2-0", "rg b")] });
  const steer = row("s-1", "user", 120, { text: "s", steer: "landed" });
  for (const rows of [[prompt, firstRun, reply, secondRun], [prompt, firstRun, reply, secondRun, steer]]) {
    const v = turnView(rows as any, new Set(), { working: true, now: START + 130_000 });
    console.log(JSON.stringify(v.map((e: any) => [e.id, e.kind, e.foldRun, e.rows?.length ?? e.items?.length, e.open])));
  }
});
