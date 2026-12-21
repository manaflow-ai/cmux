// l10n-allow-file: test fixture replies, not shipped UI.
// The four replies Leo showed on 2026-12-09, read the way a chat draws them: githubReferences (the
// reply's prose, githubRefsStore.ts's Rust scan) and resolveBare (BareReferenceChip's chat evidence).
import { beforeEach, expect, test } from "bun:test";
import { githubReferences } from "../src/githubReferences";
import { inRepoRange, observeText, resetGithubRefs, resolveBare, setChatFolder } from "../src/githubRefsStore";

const NONE = "-/-";
const seen = (...repos: string[]) =>
  observeText("elsewhere", repos.map((repo) => `https://github.com/${repo}`).join(" "));

/** What a chat draws for `text`: each reference's text and address, a bare one by the chat's evidence. */
function drawn(chat: string, text: string): [string, string][] {
  return githubReferences(text, NONE, "pull", true).flatMap((ref) => {
    if (ref.bare === undefined) return [[ref.text, ref.href] as [string, string]];
    const repo = resolveBare(chat, ref.bare);
    return repo ? [[ref.text, `https://github.com/${repo}/pull/${ref.bare}`] as [string, string]] : [];
  });
}
const pr = (repo: string, number: number) => `https://github.com/manaflow-ai/${repo}/pull/${number}`;

beforeEach(() => {
  globalThis.localStorage?.clear();
  resetGithubRefs();
  seen("manaflow-ai/cmux", "manaflow-ai/cmuxterm-hq", "manaflow-ai/cmux-infra", "manaflow-ai/cmux-ci");
});

test('"this was erroneously marked hq instead of infra"', () => {
  setChatFolder("coord", "manaflow-ai/cmuxterm-hq");
  expect(
    drawn("coord", "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095."),
  ).toEqual([
    ["cmux#78652", pr("cmux", 78652)],
    ["cmux#78659", pr("cmux", 78659)],
    ["cmux-infra #3580", pr("cmux-infra", 3580)],
    ["#3095", pr("cmux-infra", 3095)],
  ]);
});

test('"idk if we\'ve fixed link guessing yet": hq#N links by the name seen', () => {
  expect(drawn("c", "…merged, hq#52828 and cmuxterm-hq#52330.")).toEqual([
    ["hq#52828", pr("cmuxterm-hq", 52828)],
    ["cmuxterm-hq#52330", pr("cmuxterm-hq", 52330)],
  ]);
});

test("the table: cmux-ci, cmux-infra and hq numbers link", () => {
  expect(drawn("c", "| cmux-ci#899 | cmux-infra#3699 | cmux-ci#900 | hq#52826 | cmux#78440 |")).toEqual([
    ["cmux-ci#899", pr("cmux-ci", 899)],
    ["cmux-infra#3699", pr("cmux-infra", 3699)],
    ["cmux-ci#900", pr("cmux-ci", 900)],
    ["hq#52826", pr("cmuxterm-hq", 52826)],
    ["cmux#78440", pr("cmux", 78440)],
  ]);
});

test('"like this became cmux instead of cmuxterm-hq": only the chat\'s evidence binds a bare #N', () => {
  const reply =
    "six open PRs already in the land queue cover the rest: #52790, #52509, #52867, #52822, #52773 and #52290.";
  observeText("other", "cmux#52790 and https://github.com/manaflow-ai/cmux/pull/52822");
  expect(drawn("coord", reply)).toEqual([]);
  observeText("coord", "hq main Skills red: hq#52790, hq#52509, https://github.com/manaflow-ai/cmuxterm-hq/pull/52822");
  expect(drawn("coord", reply).map(([text, href]) => `${text} ${href}`)).toEqual([
    `#52790 ${pr("cmuxterm-hq", 52790)}`,
    `#52509 ${pr("cmuxterm-hq", 52509)}`,
    `#52822 ${pr("cmuxterm-hq", 52822)}`,
  ]);
});

test("bare #1/#2 never inherit an earlier PR's repo across prose or huge magnitude drops", () => {
  expect(drawn("scratch", "PR cmux#87149: Fix #1 and #2")).toEqual([["cmux#87149", pr("cmux", 87149)]]);
  expect(drawn("scratch", "cmux#87149 (all 7 helpers: #2 cgroup-freeze, #3 home/exec)")).toEqual([
    ["cmux#87149", pr("cmux", 87149)],
  ]);
  expect(drawn("scratch", "cmux#87149, #1, #2")).toEqual([["cmux#87149", pr("cmux", 87149)]]);
  // Legitimate sibling lists keep linking.
  expect(drawn("scratch", "cmux#78652, #78659, and #78660")).toEqual([
    ["cmux#78652", pr("cmux", 78652)],
    ["#78659", pr("cmux", 78659)],
    ["#78660", pr("cmux", 78660)],
  ]);
});

test("a brand-new chat in a large repo leaves bare #1/#2 as text once the repo's PR scale is known", () => {
  observeText("earlier", "Merged manaflow-ai/cmux#87149");
  expect(inRepoRange("manaflow-ai/cmux", 1)).toBe(false);
  expect(inRepoRange("manaflow-ai/cmux", 2)).toBe(false);
  expect(inRepoRange("manaflow-ai/cmux", 87150)).toBe(true);
  setChatFolder("fresh", "manaflow-ai/cmux");
  expect(drawn("fresh", "Option #1 and #2; #87150 is ready.")).toEqual([["#87150", pr("cmux", 87150)]]);
  // Without a GitHub folder, bare #1/#2 stay plain text.
  expect(drawn("no-folder", "Option #1 and #2")).toEqual([]);
});
