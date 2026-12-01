import { test } from "bun:test";
import { turnView } from "../src/agent-session/acpmux/conversation/turns";
test("probe", () => {
  globalThis.cmuxExperiments = { "live-turn-work": "open" };
  const S = Date.UTC(2026, 10, 9, 19, 0, 0), at = (s: number) => S + s * 1000;
  const row = (id: string, kind: string, s: number, extra: any = {}) => ({ id, kind, version: 1, at: at(s), ...extra });
  const rows: any[] = [row("u-1","user",0,{text:"Find"}), row("a-1","assistant",2,{text:"Looking"}),
    row("act-1","activity",3,{items:[{kind:"tool",text:"Read",tool:{id:"c-1",title:"Read",kind:"read",status:"in_progress",startedAt:at(3)}}]}),
    row("u-2","user",10,{text:"Also",steer:"waiting"})];
  const v = turnView(rows, new Set(), { working: true, agentFamily: "claude", now: at(60) } as any);
  console.log(JSON.stringify(v.map((r: any) => [r.id, r.kind, r.doingCall, r.liveState, r.items?.length])));
});
