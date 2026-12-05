// l10n-allow-file: assertions on words the pane must never show.
// The first-open repo tour is gone (Lawrence, 2026-12-04: "get rid of the 'take a tour of this repo' thing on
// onboarding thing"). It came with 7ef0c964 (Leo, 2026-11-08, #38576): a new chat in a folder no chat had used
// offered "Take a tour of this repo" under the composer, its reply's ```cmux-tour fence drew as a card, and a
// task on the card started a side chat in a new worktree. The Mac app and the iPhone app show this same pane.
// - the plain new chat draws no offer, whatever the folder;
// - a reply's ```cmux-tour fence is an ordinary code block, not a card;
// - no source imports the tour, names its offer, or ships its strings.
import { expect, test } from "bun:test";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { EmptyState } from "../src/agent-session/acpmux/EmptyState";
import { Markdown } from "../src/agent-session/acpmux/conversation/Markdown";

const src = join(import.meta.dir, "../src");
const pane = join(src, "agent-session/acpmux");

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) return entry.name === "node_modules" ? [] : sources(path);
    return /\.(tsx?|css)$/.test(entry.name) ? [path] : [];
  });
}

test("the plain new chat offers no repo tour", () => {
  const html = renderToStaticMarkup(<EmptyState entranceKey="no-tour" />);
  expect(html).toContain("data-plain-new-chat");
  expect(html).not.toContain("tour");
  expect(html).not.toContain("Take a tour");
});

test("a reply's cmux-tour fence is plain code, not a tour card", () => {
  const html = renderToStaticMarkup(<Markdown>{'```cmux-tour\n{"summary": "atlas-web is the dashboard"}\n```'}</Markdown>);
  expect(html).not.toContain("acpmux-tour");
  expect(html).toContain("atlas-web is the dashboard");
});

test("no source imports the tour, names its offer or ships its strings", () => {
  expect(existsSync(join(pane, "repoTour"))).toBe(false);
  const offenders = sources(src).filter((path) => {
    const text = readFileSync(path, "utf8");
    return /repoTour\/|Take a tour of this repo|acpmux-tour|cmux\.acpmux\.repoTour/.test(text);
  });
  expect(offenders).toEqual([]);
  const strings = readdirSync(join(pane, "Localizable.xcstrings.d")).filter((name) => name.startsWith("tour."));
  expect(strings).toEqual([]);
});
