// l10n-allow-file: test fixtures.
// A running turn keeps its activity rows visible and its "Working for" is not a disclosure control.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { JSDOM } from "jsdom";
import type { AcpmuxRow } from "../model";
import { WORKED, turnView } from "./turns";
import { WorkingFor } from "./WorkingFor";

const prompt: AcpmuxRow = { id: "p", version: 1, at: 0, kind: "user", text: "Fix it" };
const call = (id: string, status: "completed" | "in_progress") => ({
  kind: "tool",
  text: "Run",
  tool: { id, title: "Run", kind: "execute", status },
});
const work = (id: string, at: number, ...items: ReturnType<typeof call>[]) =>
  ({ id, version: 1, at, kind: "activity", items }) as AcpmuxRow;

const header = (rows: AcpmuxRow[]) =>
  turnView([prompt, ...rows], new Set(), { now: 20_000, agentFamily: "codex", working: true }).find(
    (row) => row.kind === WORKED && row.turnPhase === "running",
  )!;

test("a running header never owns a disclosure fold", () => {
  const search = {
    kind: "tool",
    text: "ToolSearch",
    tool: {
      id: "s1",
      title: "ToolSearch",
      kind: "other",
      status: "completed",
      provenance: { claudeTool: "ToolSearch" },
    },
  };
  for (const rows of [
    [],
    [work("w1", 1_000, call("c1", "in_progress"))],
    [work("w1", 1_000, call("c1", "completed"), call("c2", "in_progress"))],
    [work("w1", 1_000, search as ReturnType<typeof call>, call("c1", "in_progress"))],
  ]) {
    expect(header(rows).foldOpen).toBeUndefined();
    expect(header(rows).foldEmpty).toBeUndefined();
  }
});

test("a running header does not acquire a fold when a thought grows", () => {
  const thought = { kind: "thought", text: "Weighing the options ".repeat(10), startedAt: 1_000, endedAt: 4_000 };
  const row = header([work("w1", 1_000, thought as unknown as ReturnType<typeof call>)]);
  expect(row.foldOpen).toBeUndefined();
  expect(row.foldEmpty).toBeUndefined();
});

const draw = (row: AcpmuxRow) =>
  new JSDOM(
    `<main>${renderToStaticMarkup(
      <WorkingFor row={row} now={() => 5_000} onToggle={row.foldOpen === undefined ? undefined : () => {}} />,
    )}</main>`,
  ).window.document;
const running: AcpmuxRow = { id: "worked-p", kind: "worked", version: 1, at: 0, turnPhase: "running" };

test("a running header without a fold has no disclosure control", () => {
  const doc = draw(running);
  expect(doc.querySelector(".cv-worked__toggle")).toBeNull();
  expect(doc.querySelector(".cv-worked__chevron")?.getAttribute("class")).toContain("is-reserved");
});

test("a completed fold with work still shows the chevron and toggles", () => {
  const doc = draw({ ...running, foldOpen: false });
  const toggle = doc.querySelector<HTMLButtonElement>(".cv-worked__toggle")!;
  expect(toggle.disabled).toBe(false);
  expect(toggle.getAttribute("aria-expanded")).toBe("false");
  expect(doc.querySelector(".cv-worked__hug")!.lastElementChild!.getAttribute("class")).not.toContain("is-reserved");
});
