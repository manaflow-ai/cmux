// The detector for helper ids drawn as GitHub commits (Leo, 2026-12-12, of a lead's "012cdce" and
// "af6ac0a5" whose hover card showed github.com: "why are you labelling your helpers like that? can
// we have a more canonical representation/reference schema for helpers and such in acpmux/cmux so
// it's less weird in conjunction with the gihub linking?"). It fails when a bare hex id the prose
// does not write as a commit links to GitHub, or when `helper:<slug>` stops opening its helper.
import { expect, test } from "bun:test";
import { proseIds } from "./proseIds";
import { agentRefs } from "./agentRefsModel";

const ids = (text: string, repository?: string, quietCommits = true) =>
  proseIds(text, { repository, quietCommits }).map(({ kind, text, href }) => ({
    kind,
    text,
    href,
  }));

test("a helper's bare hex id is never a GitHub commit link", () => {
  for (const text of [
    "Helpers 012cdce and af6ac0a5 are still running.",
    "Started at 10:56. Helper a1400c2518e8625cc stalled; resumed it.",
    "SendMessage to af6ac0a5 resumed it",
  ]) {
    for (const quiet of [true, false]) {
      const linked = ids(text, "manaflow-ai/cmux", quiet).filter((id) => id.href.includes("github.com"));
      expect({ text, quiet, linked }).toEqual({ text, quiet, linked: [] });
    }
  }
});

test("a SHA the prose writes as a commit still links", () => {
  expect(ids("merged as 3f2a9c1d", "o/r").map((id) => id.href)).toEqual(["https://github.com/o/r/commit/3f2a9c1d"]);
  expect(ids("o/r#2563 (db0677c6)").map((id) => id.href)).toEqual([
    "https://github.com/o/r/pull/2563",
    "https://github.com/o/r/commit/db0677c6",
  ]);
  expect(ids("see o/r@3f2a9c1d").map((id) => id.href)).toEqual(["https://github.com/o/r/commit/3f2a9c1d"]);
});

test("helper:, session: and bg: references are agents, never commits", () => {
  expect(ids("helper:restore-lane-capacity finished; bg:3f2a9c1 runs.", "o/r")).toEqual([
    { kind: "agent", text: "helper:restore-lane-capacity", href: "" },
    { kind: "agent", text: "bg:3f2a9c1", href: "" },
  ]);
});

test("a reference resolves to this chat's helper by name or id, and opens it", () => {
  const opened: string[] = [];
  const refs = agentRefs(
    [{ id: "toolu_1", name: "Restore lane capacity", agentId: "a1400c2518e8625cc" }],
    [{ sessionId: "0193aaaa-bbbb", title: "Fix CI routing", subsession: true }],
    { helper: (id) => opened.push(`helper ${id}`), session: (id) => opened.push(`session ${id}`) },
  );
  refs.resolve("helper", "restore-lane-capacity")!.open();
  refs.byId("a1400c25")!.open();
  refs.resolve("session", "fix-ci-routing")!.open();
  refs.resolve("helper", "fix-ci-routing")!.open();
  expect(opened).toEqual(["helper toolu_1", "helper toolu_1", "session 0193aaaa-bbbb", "session 0193aaaa-bbbb"]);
  expect(refs.resolve("helper", "someone-elses")).toBeUndefined();
  expect(refs.byId("a1400c")).toBeUndefined();
});
