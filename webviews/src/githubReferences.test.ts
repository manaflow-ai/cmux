// Bare pull request references in agent replies (Leo 2026-10-20): `#22777`, `(#22664)` and
// `owner/repo#123` are links; GitHub numbers start at 1, and a URL fragment, an HTML entity or a
// word glued to the `#` is not a reference.
import { describe, expect, test } from "bun:test";
import {
  abbreviationNames,
  abbreviations,
  forgetRepositories,
  githubReferences,
  latestMentionedRepository,
  mentionedRepository,
  REPOSITORY_ALIASES,
  rememberRepositories,
  shortNames,
} from "./githubReferences";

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
    ["an unknown repository name", "subrouter-external#54"],
    // No team's own repositories (Leo 2026-11-26: "identify all the weird opinoinated fleet things
    // we shipped into the app and remove them").
    ["a team's repository name", "subrouter-internal#54 and dev-notes#843"],
    ["a team's alias", "hq#4879 and (lw#1234)"],
    ["number zero", "cmux#0"],
  ];
  // A repository-shaped name glued to a number (`dev-notes#843`) is kept with no address, for the
  // chip to resolve (BareReferenceChip); it is text until a repository is known to have it.
  test.each(falseHits)("%s stays text", (_name, text) => {
    expect(linked(text).filter(([ref, href]) => href && !ref.includes("/"))).toEqual([]);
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
    // Glued, the same: kept with its name, linked only to a repository known to have it.
    expect(reply("dev-notes#843")).toEqual([["dev-notes#843", "", 843, "dev-notes"]]);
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

// Leo 2026-12-07, of "#74561", "#74564", "cmux-infra#1470", "hq#50346" and "hq#50261" drawn as text:
// "how come we lost more links here", "i feel like the chat should be able to predict them tho".
describe("a repository's abbreviation before the number", () => {
  const linked = (text: string) =>
    githubReferences(text, undefined, "pull", true).map((ref) => [ref.text, ref.href, ref.named ?? null]);

  test("a dashed name's last word and initials", () => {
    expect(abbreviations("cmuxterm-hq")).toEqual(["hq", "ch"]);
    expect(abbreviations("leo-workspace")).toEqual(["workspace", "lw"]);
    expect(abbreviations("cmux-infra")).toEqual(["infra"]);
    expect(abbreviations("cmux")).toEqual([]);
  });

  test("prose glued to a number is never an abbreviation", () => {
    expect(abbreviations("pull-request")).toEqual(["request"]);
    expect(abbreviations("pr-tools")).toEqual(["tools", "pt"]);
    expect(abbreviationNames(["a/pr-review"]).has("pr")).toBe(false);
  });

  test("two repositories that shorten alike are named by neither; a full name wins", () => {
    const names = abbreviationNames(["a/cmuxterm-hq", "b/other-hq", "c/hq-tools", "d/tools"]);
    expect(names.has("hq")).toBe(false);
    expect(names.has("tools")).toBe(false);
    expect(names.get("ch")).toBe("a/cmuxterm-hq");
  });

  test("this machine's repositories: hq, lw, infra link", () => {
    rememberRepositories(["manaflow-ai/cmuxterm-hq", "teamleaderleo/leo-workspace", "manaflow-ai/cmux-infra"]);
    try {
      expect(linked("hq#50346, lw#19070 and infra#1470")).toEqual([
        ["hq#50346", "https://github.com/manaflow-ai/cmuxterm-hq/pull/50346", null],
        ["lw#19070", "https://github.com/teamleaderleo/leo-workspace/pull/19070", null],
        ["infra#1470", "https://github.com/manaflow-ai/cmux-infra/pull/1470", null],
      ]);
      expect(linked("cmux-infra#1470")).toEqual([
        ["cmux-infra#1470", "https://github.com/manaflow-ai/cmux-infra/pull/1470", null],
      ]);
      // "PR#12" and "CI#3" stay prose.
      expect(linked("PR#12 and CI#3").filter(([, href]) => href)).toEqual([]);
    } finally {
      forgetRepositories();
    }
  });

  test("a name no repository here has is kept with its name, unlinked", () => {
    expect(linked("cmux-infra#1470 and foo#12")).toEqual([["cmux-infra#1470", "", "cmux-infra"]]);
  });
});
