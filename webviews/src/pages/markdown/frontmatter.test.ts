// Front matter reads as a quiet header in the rich view (frontmatter.ts): the name or title, the
// description under it, short values as chips, the rest as key and value rows. The raw block keeps
// the text verbatim, so the header is a view only and a save never rewrites it (sourceMap.ts).
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { frontmatterHeader, frontmatterParts, frontmatterRows } from "./frontmatter";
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

test("front matter with no key: value line has no header", () => {
  expect(frontmatterRows("")).toBeNull();
  expect(frontmatterRows("just some words\n- a list")).toBeNull();
});

test("the name or title heads the view, the description sits under it, short values become chips", () => {
  const parts = frontmatterParts(frontmatterRows(SKILL)!);
  expect(parts.title?.value).toBe("agent-harnesses");
  expect(parts.description?.value).toStartWith("Choose the model");
  expect(parts.chips).toEqual([{ key: "cmux-managed", value: "true" }]);
  expect(parts.rows).toEqual([]);

  const plan = frontmatterParts(frontmatterRows(YAML)!);
  expect(plan.title?.value).toBe("Search rollout: phase 2");
  expect(plan.description?.value).toBe("Ships behind a flag, one region at a time.");
  expect(plan.chips.map((row) => row.key)).toEqual(["status", "owners", "tags"]);
  // Key and value past what a chip shows in full: a row.
  expect(plan.rows.map((row) => row.key)).toEqual(["review"]);
  // An empty value shows nothing.
  expect([...plan.chips, ...plan.rows].some((row) => row.key === "empty")).toBe(false);
});

test("long values, long lists and long keys stay rows; no title or description key leaves them out", () => {
  const long = "x".repeat(80);
  const parts = frontmatterParts(
    frontmatterRows(
      `id: 7\nnote: ${long}\nreviewers: [alice-longname, bob-longname, carol-longname]\n` +
        "enable-experimental-feature-flag-for-rollout: true",
    )!,
  );
  expect(parts.title).toBeUndefined();
  expect(parts.description).toBeUndefined();
  expect(parts.chips.map((row) => row.key)).toEqual(["id"]);
  expect(parts.rows.map((row) => row.key)).toEqual([
    "note",
    "reviewers",
    "enable-experimental-feature-flag-for-rollout",
  ]);
});

test("title wins over name, whatever their order in the file", () => {
  const parts = frontmatterParts(frontmatterRows("name: Jane Doe\ntitle: Quarterly plan")!);
  expect(parts.title?.value).toBe("Quarterly plan");
  expect(parts.chips).toEqual([{ key: "name", value: "Jane Doe" }]);
});

test("front matter whose values are all empty has no header, so its folded source stays", () => {
  expect(frontmatterRows("tags: []\ndraft:")).not.toBeNull();
  expect(frontmatterHeader(frontmatterRows("tags: []\ndraft:")!)).toBeNull();
});

test("the header shows a boolean (any YAML spelling) as its key alone, struck through when false", () => {
  const header = frontmatterHeader(frontmatterRows(`${SKILL}\ndraft: False\nversion: 0.42.0\nlisted: yes`)!)!;
  expect(header.querySelector("table")).toBeNull();
  expect(header.querySelector(".md-frontmatter-title")?.textContent).toBe("agent-harnesses");
  expect(header.querySelector(".md-frontmatter-description")?.textContent).toStartWith("Choose the model");
  const chips = [...header.querySelectorAll(".md-frontmatter-chip")];
  expect(chips.map((chip) => chip.textContent)).toEqual(["cmux-managed", "draft", "version0.42.0", "listed"]);
  expect(chips[0]!.classList.contains("md-frontmatter-on")).toBe(true);
  expect(chips[1]!.classList.contains("md-frontmatter-off")).toBe(true);
  expect(chips[3]!.classList.contains("md-frontmatter-on")).toBe(true);
  // The chip's tooltip keeps the exact key and value.
  expect(chips[2]!.getAttribute("title")).toBe("version: 0.42.0");
});

test("the header reads the raw block's own text, which stays as written", () => {
  const text = `---\n${YAML}\n---\n\n# Plan\n`;
  const { body } = splitFrontMatter(text.slice(0, frontMatterLength(text)));
  expect(body).toBe(YAML);
  expect(frontmatterRows(body)?.[0]).toEqual({ key: "title", value: "Search rollout: phase 2" });
  // TOML front matter (`key = value`) keeps the folded source alone.
  expect(frontmatterRows('title = "Plan"')).toBeNull();
});
