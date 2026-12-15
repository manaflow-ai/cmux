import { expect, test } from "bun:test";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";
import { liveToolOutput, rowsWithLiveOutput } from "../src/agent-session/acpmux/liveToolOutput";

const call = (id: string, output: string): AcpmuxActivity => ({
  kind: "tool",
  text: "",
  tool: { id, title: "command", status: "in_progress", output },
});

const row = (id: string, items: AcpmuxActivity[]): AcpmuxRow => ({
  id,
  kind: "activity",
  at: 0,
  version: 1,
  items,
});

test("an unrelated live output does not allocate an items projection for each history row", () => {
  const history = row("history", [call("finished", "done")]);
  const rows = [history];
  let projections = 0;
  history.items = new Proxy(history.items!, {
    get(target, key, receiver) {
      if (key === "map" || key === "slice") projections++;
      return Reflect.get(target, key, receiver);
    },
  });
  liveToolOutput.set("other-call", "new", "old");
  try {
    expect(rowsWithLiveOutput(rows)).toBe(rows);
    expect(projections).toBe(0);
  } finally {
    liveToolOutput.settle(liveToolOutput.redraw());
  }
});

test("live output copies only affected rows, accumulates versions and ignores a stale drawn value", () => {
  const before = row("updated", [call("one", "old"), call("two", "prior"), call("stale", "later")]);
  const unchanged = row("unchanged", [call("done", "done")]);
  liveToolOutput.set("one", "middle", "old");
  liveToolOutput.set("one", "new", "middle");
  liveToolOutput.set("two", "next", "prior");
  liveToolOutput.set("stale", "ignored", "earlier");
  try {
    const rows = [unchanged, before];
    const result = rowsWithLiveOutput(rows);
    expect(result[0]).toBe(unchanged);
    expect(result[1]?.version).toBe(4);
    expect(result[1]?.items?.map((item) => item.tool?.output)).toEqual(["new", "next", "later"]);
    expect(result[1]?.items?.[2]).toBe(before.items?.[2]);
    expect(before.items?.[0]?.tool?.output).toBe("old");
    liveToolOutput.settle(liveToolOutput.redraw());
    expect(rowsWithLiveOutput(rows)).toBe(rows);
  } finally {
    liveToolOutput.settle(liveToolOutput.redraw());
  }
});
