import { expect, test } from "bun:test";
import { ProjectOrder } from "./projectOrder";

const project = (cwd: string) => ({ cwd, label: cwd.slice(1) });

test("keeps painted project slots stable across host and chat arrivals", () => {
  const order = new ProjectOrder<{ cwd: string; label: string }>();
  const placed: string[] = [];
  const frame = (projects: string[], recent: string[]) => {
    const rows = order.order(projects.map(project), recent, 0).map((row) => row.cwd);
    for (let index = 0; index < Math.min(12, rows.length); index += 1)
      if (placed[index] !== undefined && placed[index] !== rows[index]) throw new Error(`slot ${index} moved`);
    placed.splice(0, rows.length, ...rows);
    return rows;
  };

  expect(frame(["/a", "/b", "/c"], ["/a", "/b", "/c"])).toEqual(["/a", "/b", "/c"]);
  expect(frame(["/c", "/b", "/a", "/d"], ["/c", "/b", "/a"])).toEqual(["/a", "/b", "/c", "/d"]);
  expect(frame(["/d", "/c", "/b", "/a"], ["/d", "/c", "/b", "/a"])).toEqual(["/a", "/b", "/c", "/d"]);
  expect(order.stats).toEqual({ sorts: 2, sortedItems: 4 });
});

test("sorts only the initial rows and newly arriving projects", () => {
  const order = new ProjectOrder<{ cwd: string }>();
  const projects = (n: number, from = 0) => Array.from({ length: n }, (_, i) => ({ cwd: `/p${from + i}` }));
  const initial = projects(1_000);
  order.order(initial, initial.map((row) => row.cwd).reverse(), 0);
  for (let i = 0; i < 40; i += 1) order.order(initial, initial.map((row) => row.cwd).reverse(), 0);
  order.order([...initial, ...projects(10, 1_000)], ["/p1009", ...initial.map((row) => row.cwd)], 0);
  expect(order.stats).toEqual({ sorts: 2, sortedItems: 1_010 });
});

test("a new opening starts from its current recency order", () => {
  const order = new ProjectOrder<{ cwd: string }>();
  const projects = ["/a", "/b", "/c"].map((cwd) => ({ cwd }));
  expect(order.order(projects, ["/a", "/b", "/c"], 0).map((row) => row.cwd)).toEqual(["/a", "/b", "/c"]);
  expect(order.order(projects, ["/c", "/b", "/a"], 1).map((row) => row.cwd)).toEqual(["/c", "/b", "/a"]);
});
