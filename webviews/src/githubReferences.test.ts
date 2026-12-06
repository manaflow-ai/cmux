// Bare pull request references in agent replies (Leo 2026-10-20): `#22777`, `(#22664)` and
// `owner/repo#123` are links; GitHub numbers start at 1, and a URL fragment, an HTML entity or a
// word glued to the `#` is not a reference.
import { describe, expect, test } from "bun:test";
import {
  forgetRepositories,
  githubIssueLink,
  githubReferences,
  latestMentionedRepository,
  mentionedRepository,
  REPOSITORY_ALIASES,
  rememberRepositories,
  shortNames,
} from "./githubReferences";

describe("githubIssueLink", () => {
  test("accepts a lone issue URL and normalizes a trailing slash", () => {
    expect(githubIssueLink("  https://github.com/manaflow-ai/cmux/issues/123/  ")).toEqual({
      url: "https://github.com/manaflow-ai/cmux/issues/123",
      owner: "manaflow-ai",
      repository: "cmux",
      number: 123,
    });
  });

  test.each([
    "https://github.com/manaflow-ai/cmux/Issues/123",
    "https://github.com/manaflow-ai/cmux/issues/0",
    "https://github.com/manaflow-ai/cmux/issues/12345678901",
    "https://github.com/manaflow-ai/cmux/pull/123",
    "https://github.com/manaflow-ai/cmux/issues/123\nplease fix",
    "http://github.com/manaflow-ai/cmux/issues/123",
    "https://github.com/login/issues/123",
  ])("rejects %s", (url) => {
    expect(githubIssueLink(url)).toBeUndefined();
  });
});

const REPO = "manaflow-ai/cmux";

describe("githubReferences", () => {
  const cases: Array<[name: string, text: string, refs: Array<[text: string, href: string]>]> = [
    ["bare number", "landed in #22777", [["#22777", `https://github.com/${REPO}/issues/22777`]]],
    ["in parentheses", "fix the bar (#22664)", [["#22664", `https://github.com/${REPO}/issues/22664`]]],
    ["qualified", "see owner/repo#123", [["owner/repo#123", "https://github.com/owner/repo/issues/123"]]],
    ["word glued to #", "foo#12", []],
    ["number zero", "a/b#0 and #0", []],
    ["leading zero", "a/b#012 and #012", []],
    ["more than ten digits", "a/b#12345678901 and #12345678901", []],
    ["letters after the number", "#12abc", []],
    ["URL fragment", "https://x.com/#12", []],
    ["HTML entity", "&#123; and &#x7b;", []],
    [
      "at line start (a heading needs a space)",
      "#1 first\n#2 second",
      [
        ["#1", `https://github.com/${REPO}/issues/1`],
        ["#2", `https://github.com/${REPO}/issues/2`],
      ],
    ],
    [
      "repository with dots",
      "vercel/next.js#123",
      [["vercel/next.js#123", "https://github.com/vercel/next.js/issues/123"]],
    ],
    [
      "repository with dashes and underscores",
      "my-org/my_repo.v2#7",
      [["my-org/my_repo.v2#7", "https://github.com/my-org/my_repo.v2/issues/7"]],
    ],
    ["trailing period", "fixed in #12.", [["#12", `https://github.com/${REPO}/issues/12`]]],
    [
      "trailing comma",
      "#12, #13",
      [
        ["#12", `https://github.com/${REPO}/issues/12`],
        ["#13", `https://github.com/${REPO}/issues/13`],
      ],
    ],
    ["trailing parenthesis", "(see a/b#3)", [["a/b#3", "https://github.com/a/b/issues/3"]]],
  ];
  test.each(cases)("%s", (_name, text, refs) => {
    expect(githubReferences(text, REPO).map((ref) => [ref.text, ref.href])).toEqual(refs);
  });

  test("a bare number needs a repository; a qualified one does not", () => {
    expect(githubReferences("#12 and a/b#3").map((ref) => ref.text)).toEqual(["a/b#3"]);
  });

  test("references can link to the pull request address", () => {
    expect(githubReferences("#5 and a/b#6", REPO, "pull").map((ref) => ref.href)).toEqual([
      `https://github.com/${REPO}/pull/5`,
      "https://github.com/a/b/pull/6",
    ]);
  });
});

// A known repository's short name links in an agent reply (Leo 2026-11-07, on
// "subrouter-internal#54": "should we auto-render this as a link?").
describe("short repository names", () => {
  const pull = (repository: string, number: number) => `https://github.com/${repository}/pull/${number}`;
  const linked = (text: string, repository?: string) =>
    githubReferences(text, repository, "pull", true).map((ref) => [ref.text, ref.href]);

  const positives: Array<[name: string, text: string, refs: Array<[text: string, href: string]>]> = [
    ["cmux", "landed as cmux#37758.", [["cmux#37758", pull("manaflow-ai/cmux", 37758)]]],
    ["any case", "Cmux#5", [["Cmux#5", pull("manaflow-ai/cmux", 5)]]],
    ["owner/repo always", "acme/widgets#9", [["acme/widgets#9", pull("acme/widgets", 9)]]],
  ];
  test.each(positives)("%s", (_name, text, refs) => {
    expect(linked(text)).toEqual(refs);
  });

  const falseHits: Array<[name: string, text: string]> = [
    ["a list number", "#1 first, #2 second"],
    ["C#", "written in C# and F#"],
    ["F#7", "the chord F#7"],
    ["a color", "color #123456 and #fff"],
    ["issue #1 of 3 with no repository", "issue #1 of 3"],
    ["a URL fragment", "https://example.com/docs#12 and x.com/cmux#3"],
    ["a word glued to #", "foo#12 and repo#3 and internal#54"],
    ["a path", "src/cmux#12/x is a path"],
    ["an email", "mail cmux@example.com#1"],
    // No team's own repositories (Leo 2026-11-26: "identify all the weird opinoinated fleet things
    // we shipped into the app and remove them").
    ["a team's alias", "hq#4879 and (lw#1234)"],
    ["number zero", "cmux#0"],
  ];
  test.each(falseHits)("%s stays text", (_name, text) => {
    expect(linked(text).filter(([ref]) => !ref.includes("/"))).toEqual([]);
  });

  // An unknown repository-shaped name has no link of its own: only the transcript's evidence
  // resolves it (Leo 2026-12-06, of "leo-workspace#19700": "this isn't getting properly linked").
  test.each([
    ["an unknown repository name", "subrouter-external#54", ["subrouter-external#54"]],
    ["a team's repository name", "subrouter-internal#54 and dev-notes#843", ["subrouter-internal#54", "dev-notes#843"]],
  ])("%s waits for the transcript", (_name, text, refs) => {
    expect(linked(text)).toEqual(refs.map((ref) => [ref, ""]));
  });

  test("a name two known repositories share names neither", () => {
    const names = shortNames(["a/tools", "b/tools", "c/app"]);
    expect([...names]).toEqual([["app", "c/app"]]);
  });

  test("only agent replies take short names", () => {
    expect(githubReferences("cmux#54")).toEqual([]);
    expect(REPOSITORY_ALIASES.get("cmux")).toBe("manaflow-ai/cmux");
  });
});

describe("mentionedRepository", () => {
  const cases: Array<[name: string, text: string, repository: string | undefined]> = [
    ["the last qualified reference", "see manaflow-ai/cmux#1 and vercel/next.js#2", "vercel/next.js"],
    ["a reference after a URL", "https://github.com/a/b/pull/3 then c/d#4", "c/d"],
    ["a URL after a reference", "c/d#4 then https://github.com/a/b/pull/3", "a/b"],
    ["a URL without a scheme", "cloned github.com/a/b.git", "a/b"],
    ["a URL ending a sentence", "it lives at https://github.com/a/b.", "a/b"],
    ["a .git URL ending a sentence", "clone https://github.com/a/b.git.", "a/b"],
    ["github.com's own pages", "open https://github.com/login/device or github.com/settings/tokens", undefined],
    ["an organization page", "see github.com/orgs/manaflow-ai/projects/3", undefined],
    ["a markdown link", "[the PR](https://github.com/a/b/pull/9)", "a/b"],
    ["a code span", "run `gh pr view a/b#1`", undefined],
    ["a fenced block", "```\na/b#1 https://github.com/c/d\n```", undefined],
    ["a bare number only", "landed in #12", undefined],
    ["nothing", "plain words", undefined],
  ];
  test.each(cases)("%s", (_name, text, repository) => {
    expect(mentionedRepository(text)).toBe(repository);
  });
});

describe("latestMentionedRepository", () => {
  test("the latest text with a mention wins; code and empty texts are skipped", () => {
    expect(latestMentionedRepository(["x/y#1", "plain", undefined, "`a/b#1`"])).toBe("x/y");
    expect(latestMentionedRepository(["x/y#1", "then github.com/p/q/issues/2"])).toBe("p/q");
    expect(latestMentionedRepository([])).toBeUndefined();
  });
});

// A repository's name before the number names it (Leo 2026-12-05, of "dev-notes #19225" drawn
// as cmux#19225: "wrong repo attribution"): `REPO #N`, `REPO#N` and `OWNER/REPO #N` link to that
// repository when this machine has it; an unknown one is text, never the folder's link.
describe("a repository named before the number", () => {
  const pull = (repository: string, number: number) => `https://github.com/${repository}/pull/${number}`;
  const reply = (text: string, repository = REPO) =>
    githubReferences(text, repository, "pull", true).map((ref) => [ref.text, ref.href, ref.bare, ref.named]);

  test("OWNER/REPO #N names its repository", () => {
    expect(reply("merged someone/dev-notes #19225 today")).toEqual([
      ["someone/dev-notes #19225", pull("someone/dev-notes", 19225), undefined, undefined],
    ]);
  });

  test("a machine repository's name, glued or one space before", () => {
    rememberRepositories(["someone/dev-notes", "acme/hq", undefined, "not a repo"]);
    try {
      expect(reply("as dev-notes #19225, hq #12 and dev-notes#843")).toEqual([
        ["dev-notes #19225", pull("someone/dev-notes", 19225), undefined, undefined],
        ["hq #12", pull("acme/hq", 12), undefined, undefined],
        ["dev-notes#843", pull("someone/dev-notes", 843), undefined, undefined],
      ]);
      // cmux stays cmux's.
      expect(reply("cmux #5 and cmux#6").map(([, href]) => href)).toEqual([
        pull("manaflow-ai/cmux", 5),
        pull("manaflow-ai/cmux", 6),
      ]);
    } finally {
      forgetRepositories();
    }
  });

  test("an unknown repository-shaped name is kept for the transcript, never the folder's link", () => {
    expect(reply("as dev-notes #19225. I")).toEqual([["dev-notes #19225", "", 19225, "dev-notes"]]);
    // Glued, the same (Leo 2026-12-06, of "leo-workspace#19700": "this isn't getting properly linked").
    expect(reply("in leo-workspace#19700, which")).toEqual([["leo-workspace#19700", "", 19700, "leo-workspace"]]);
    expect(reply("dev-notes#843")).toEqual([["dev-notes#843", "", 843, "dev-notes"]]);
    // A prose word glued to a number stays text.
    expect(reply("foo#12 and F#7")).toEqual([]);
    // The markdown editor (no aliases) keeps the glued form text too.
    expect(githubReferences("see dev-notes#12", REPO)).toEqual([]);
    // The markdown editor has no transcript: the number is text.
    expect(githubReferences("see dev-notes #12", REPO)).toEqual([]);
  });

  test("two machine repositories of one name name neither", () => {
    rememberRepositories(["a/tools", "b/tools"]);
    try {
      expect(reply("tools #3")).toEqual([]);
      expect(reply("tools#3")).toEqual([]);
    } finally {
      forgetRepositories();
    }
  });

  test.each([
    ["PR #12", "PR "],
    ["fixes #12", "fixes "],
    ["issue #12", "issue "],
    ["step 3 #12", "step 3 "],
    ["e.g. #12", "e.g. "],
    ["and/or #12", "and/or "],
  ])("a prose word before the number leaves a bare #N: %s", (text, before) => {
    expect(reply(text)).toEqual([["#12", pull(REPO, 12), 12, undefined]]);
    expect(githubReferences(text, REPO)[0]?.start).toBe(before.length);
  });

  test("mentionedRepository reads OWNER/REPO #N", () => {
    expect(mentionedRepository("landed as acme/widgets-app #9")).toBe("acme/widgets-app");
  });
});
