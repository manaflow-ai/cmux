// l10n-allow-file: test assertions on English UI text.
// A compaction that runs out of turn (after the turn ended, or between turns) has no live line to
// fold into, so its own row shows while it runs. That row reads as the live line does while it
// compacts: the same words under the one shimmer, no spinner icon (Leo, 2026-11-29: "this is some
// sort of weird special compact that occurs out-of turn that doesnt have the same appearance as the
// usual non-icon glimmer"). Once it ends it is a note again, with its summary icon.
import { expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { importWithDom } from "./support/importWithDom";

const { CompactionNote } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/CompactionNote"));

test("a running compaction row draws the live line's shimmer and words, with no icon", () => {
  const html = renderToStaticMarkup(<CompactionNote compaction={{ state: "running" }} />);
  expect(html).toContain("cv-worked--live");
  expect(html).toContain("is-shimmer");
  expect(html).toContain("cv-shimmer__band");
  expect(html).toContain("Compacting conversation…");
  expect(html).not.toContain("cv-tool__icon");
});

test("a running cache or account-switch compaction keeps its own words under the same look", () => {
  const html = renderToStaticMarkup(<CompactionNote compaction={{ state: "running", reason: "account_switch" }} />);
  expect(html).toContain("is-shimmer");
  expect(html).not.toContain("cv-tool__icon");
});

test("a finished compaction is a note with its icon again", () => {
  const html = renderToStaticMarkup(<CompactionNote compaction={{ state: "completed" }} />);
  expect(html).toContain("cv-tool__icon");
  expect(html).not.toContain("is-shimmer");
});
