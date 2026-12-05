// Front matter reads as a compact key and value table in the rich view (frontmatter.ts): one row per
// key, in file order. The raw block keeps the text verbatim, so the table is a view only and a save
// never rewrites it (sourceMap.ts).
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { frontmatterRows, frontmatterTable, frontmatterValueKind } from "./frontmatter";
import { frontMatterLength, splitFrontMatter } from "./sourceMap";

const dom = new JSDOM("<!doctype html><html><body></body></html>");
const globals = globalThis as Record<string, unknown>;
const savedDocument = globals.document;
globals.document = dom.window.document;

afterAll(() => {
  globals.document = savedDocument;
  dom.window.close();
});

const YAML = `title: "Search rollout: phase 2"
status: in review # still open
owners: [ada, "grace, h", linus]
tags:
  - search
  - rollout
review:
  due: 2026-12-01
  reviewer: linus
summary: >
  Ships behind a flag,
  one region at a time.
empty:
# a comment line`;

// The skill file of the report (Lawrence, 2026-12-04): a long description and one boolean.
const SKILL = `name: agent-harnesses
description: Choose the model, effort and approval mode for each coding agent (Claude Code, Codex, Antigravity, OpenCode, Cursor's CLI, pi and others) the way the person chose them, without hard-coded model ids or stale flags.
cmux-managed: true`;

test("top-level keys become rows; lists, nested maps and block scalars show compactly", () => {
  expect(frontmatterRows(YAML)).toEqual([
    { key: "title", value: "Search rollout: phase 2" },
    { key: "status", value: "in review" },
    { key: "owners", value: ["ada", "grace, h", "linus"] },
    { key: "tags", value: ["search", "rollout"] },
    { key: "review", value: "due: 2026-12-01; reviewer: linus" },
    { key: "summary", value: "Ships behind a flag, one region at a time." },
    { key: "empty", value: "" },
  ]);
});

test("front matter with no key: value line has no table", () => {
  expect(frontmatterRows("")).toBeNull();
  expect(frontmatterRows("just some words\n- a list")).toBeNull();
});

const tableRows = (table: HTMLElement) =>
  [...table.querySelectorAll(".md-frontmatter-row")].map((row) => [
    row.querySelector(".md-frontmatter-key")?.textContent,
    row.querySelector(".md-frontmatter-value")?.textContent,
  ]);

test("every key is one row, in file order, key then value; a key with no value shows a dash", () => {
  const table = frontmatterTable(frontmatterRows(YAML)!)!;
  expect(table.classList.contains("md-frontmatter")).toBe(true);
  expect(tableRows(table)).toEqual([
    ["title", "Search rollout: phase 2"],
    ["status", "in review"],
    ["owners", "adagrace, hlinus"],
    ["tags", "searchrollout"],
    ["review", "due: 2026-12-01; reviewer: linus"],
    ["summary", "Ships behind a flag, one region at a time."],
    ["empty", "—"],
  ]);
  expect(table.querySelector('[data-key="empty"]')?.getAttribute("data-kind")).toBe("empty");
  // A list's items are separate chips, so "grace, h" stays one item.
  expect([...table.querySelectorAll('[data-key="owners"] .md-frontmatter-item')].map((item) => item.textContent)).toEqual([
    "ada",
    "grace, h",
    "linus",
  ]);
});

test("the skill file of the report: its name, its long description and its boolean, each a row", () => {
  const table = frontmatterTable(frontmatterRows(SKILL)!)!;
  expect(tableRows(table).map(([key]) => key)).toEqual(["name", "description", "cmux-managed"]);
  expect(table.querySelector('[data-key="description"] .md-frontmatter-value')?.textContent).toStartWith("Choose the model");
  // The name or title row is the table's bold lead row.
  expect(table.querySelector("[data-lead]")?.getAttribute("data-key")).toBe("name");
  // A <table> with border-collapse cannot clip its rounded corners (the bug of the report): no table element.
  expect(table.querySelector("table")).toBeNull();
});

test("title, not name, is the bold lead row, whatever their order; rows keep file order", () => {
  const table = frontmatterTable(frontmatterRows("name: Jane Doe\ntitle: Quarterly plan")!)!;
  expect(table.querySelector("[data-lead]")?.getAttribute("data-key")).toBe("title");
  expect(tableRows(table).map(([key]) => key)).toEqual(["name", "title"]);
});

test("a value's kind sets how it reads: booleans in any YAML spelling, numbers, dates, links, lists", () => {
  expect(["true", "False", "yes", "off"].map(frontmatterValueKind)).toEqual(["bool", "bool", "bool", "bool"]);
  expect(frontmatterValueKind("0.42.0")).toBe("number");
  expect(frontmatterValueKind("-3")).toBe("number");
  expect(frontmatterValueKind("2026-12-01")).toBe("date");
  expect(frontmatterValueKind("2026-12-01T09:30:00Z")).toBe("date");
  // Text that only starts with a date is text, not a date in mono.
  expect(frontmatterValueKind("2026-12-01 launch slipped to Q1")).toBe("text");
  expect(frontmatterValueKind("https://example.com/a")).toBe("url");
  expect(frontmatterValueKind(["a"])).toBe("list");
  expect(frontmatterValueKind("in review")).toBe("text");
  const table = frontmatterTable(frontmatterRows('draft: False\nversion: 0.42.0\nlocale: "no"')!)!;
  // Every value shows as written (a Norwegian `"no"` stays "no"); the kind only sets the style.
  expect(tableRows(table)).toEqual([["draft", "False"], ["version", "0.42.0"], ["locale", "no"]]);
  expect(table.querySelector('[data-key="draft"]')?.getAttribute("data-kind")).toBe("bool");
});

test("front matter whose values are all empty has no table, so its folded source stays", () => {
  expect(frontmatterRows("tags: []\ndraft:")).not.toBeNull();
  expect(frontmatterTable(frontmatterRows("tags: []\ndraft:")!)).toBeNull();
});

test("a key's full text stays in its tooltip, however narrow its column", () => {
  const key = "enable-experimental-feature-flag-for-rollout";
  const table = frontmatterTable(frontmatterRows(`${key}: true`)!)!;
  expect(table.querySelector(".md-frontmatter-key")?.getAttribute("title")).toBe(key);
});

test("the table reads the raw block's own text, which stays as written", () => {
  const text = `---\n${YAML}\n---\n\n# Plan\n`;
  const { body } = splitFrontMatter(text.slice(0, frontMatterLength(text)));
  expect(body).toBe(YAML);
  expect(frontmatterRows(body)?.[0]).toEqual({ key: "title", value: "Search rollout: phase 2" });
  // TOML front matter (`key = value`) keeps the folded source alone.
  expect(frontmatterRows('title = "Plan"')).toBeNull();
});
