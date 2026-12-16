import { expect, test } from "bun:test";
import path from "node:path";
import { compareToBaseline, findUnboundedListMaps } from "../scripts/check-unbounded-list-maps";

const file = path.resolve(import.meta.dir, "../src/Example.tsx");
const find = (body: string) => findUnboundedListMaps(file, body);

test("a JSX map over a data list is named", () => {
  expect(find(`export const A = ({ reports }) => <ul>{reports.map((r) => <li key={r.id} />)}</ul>;`)).toEqual([
    "src/Example.tsx:1",
  ]);
  expect(
    find(`export const A = ({ snap }) => <ul>{snap.sessions.filter(Boolean).map((s) => <li />)}</ul>;`),
  ).toHaveLength(1);
});

test("a bounded map stays: cut, constant, literal, a window, or not JSX", () => {
  expect(find(`export const A = ({ rows }) => <ul>{rows.slice(0, 5).map((r) => <li />)}</ul>;`)).toEqual([]);
  expect(find(`export const A = () => <ul>{ROWS.map((r) => <li />)}</ul>;`)).toEqual([]);
  expect(find(`export const A = ({ v }) => <ul>{v.getVirtualItems().map((r) => <li />)}</ul>;`)).toEqual([]);
  expect(find(`export const A = ({ visibleRows }) => <ul>{visibleRows.map((r) => <li />)}</ul>;`)).toEqual([]);
  expect(find(`export const ids = (rows) => rows.map((r) => r.id);`)).toEqual([]);
});

test("a map inside a VirtualList renderRow stays", () => {
  expect(
    find(
      `export const A = ({ rows }) => <VirtualList count={rows.length} renderRow={(i) => <div>{rows[i].lines.map((l) => <span />)}</div>} />;`,
    ),
  ).toEqual([]);
});

test("a map marked visible-only-ok with a reason stays; a bare marker does not", () => {
  expect(
    find(`export const A = ({ items }) => (
  <ul>
    {/* visible-only-ok: a question's options, four at most */}
    {items.map((r) => <li />)}
  </ul>
);`),
  ).toEqual([]);
  expect(
    find(`export const A = ({ items }) => (
  <ul>
    {/* visible-only-ok: */}
    {items.map((r) => <li />)}
  </ul>
);`),
  ).toHaveLength(1);
});

test("the baseline only moves down", () => {
  const found = new Map([
    ["src/A.tsx", ["src/A.tsx:1", "src/A.tsx:9"]],
    ["src/B.tsx", ["src/B.tsx:3"]],
  ]);
  const baseline = new Map([
    ["src/A.tsx", 1],
    ["src/B.tsx", 2],
    ["src/Gone.tsx", 4],
  ]);
  const { grew, shrank } = compareToBaseline(found, baseline, (f) => f !== "src/Gone.tsx");
  expect(grew).toHaveLength(1);
  expect(grew[0]).toContain("src/A.tsx: 2 whole-list maps, baseline 1");
  expect(shrank).toEqual(["  src/B.tsx: 1 whole-list maps, baseline 2"]);
});
