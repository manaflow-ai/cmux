// A GitHub reference in a reply's prose is the pull request chip, whatever form names it (Leo
// 2026-11-07, on "Relay deploy (subrouter-internal#54):": "should we auto-render this as a link?").
// A code span, a code block, a link's label and a URL keep theirs as written.
import { expect, test, afterEach } from "bun:test";
import { observeText, resetGithubRefs } from "../../../githubRefsStore";
import { renderToStaticMarkup } from "react-dom/server";
import { Markdown } from "./Markdown";
import { createHelperLinkIndex, HelperLinksContext } from "./helperLinks";

const hrefs = (markdown: string) =>
  [...renderToStaticMarkup(<Markdown>{markdown}</Markdown>).matchAll(/<a\b[^>]*href="([^"]+)"/g)].map(
    (match) => match[1]!,
  );

test("a known repository's short name is its pull request chip", () => {
  const html = renderToStaticMarkup(<Markdown>{"- Relay deploy (cmux#54):"}</Markdown>);
  expect(html).toContain('href="https://github.com/manaflow-ai/cmux/pull/54"');
  expect(html).toContain('<span class="cv-chip__label">cmux#54</span>');
  expect(html).toContain("cv-chip__icon--gh");
});

test("every form links: owner/repo#N and cmux's short name", () => {
  expect(hrefs("acme/widgets#9 and cmux#37758")).toEqual([
    "https://github.com/acme/widgets/pull/9",
    "https://github.com/manaflow-ai/cmux/pull/37758",
  ]);
});

// No team's own repositories are known names: a person's lw#12 or hq#4879 is theirs (Leo
// 2026-11-26: "identify all the weird opinoinated fleet things we shipped into the app and remove
// them").
test("a team's short names stay text", () => {
  expect(hrefs("lw#12, hq#4879, subrouter-internal#54 and leo-workspace#843")).toEqual([]);
});

test("code, a link's label and a URL keep a reference as written", () => {
  expect(hrefs("`cmux#1`\n\n```\nsubrouter-internal#2\n```")).toEqual([]);
  expect(hrefs("[about cmux#3](https://example.com/a)")).toEqual(["https://example.com/a"]);
  expect(hrefs("open https://example.com/?repo=hq#4 now")).toEqual(["https://example.com/?repo=hq#4"]);
});

test("look-alikes stay text", () => {
  expect(hrefs("C# and F#7, color #123456, issue #1 of 3, foo#12, subrouter-external#5")).toEqual([]);
});

test("known child helper hex prefixes take priority over GitHub commit auto-linking", () => {
  const helpers = createHelperLinkIndex([
    {
      id: "call_helper_1",
      kind: "subagent",
      label: "Codebase Researcher",
      ids: ["call_helper_1", "af37618c-1234-5678-9abc-def012345678"],
      open: () => undefined,
    },
  ]);
  const html = renderToStaticMarkup(
    <HelperLinksContext.Provider value={helpers}>
      <Markdown githubRepository="manaflow-ai/cmux">{"Helper af37618c checked commit 9a8b7c6d."}</Markdown>
    </HelperLinksContext.Provider>,
  );
  expect(html).toContain('data-helper-link=""');
  expect(html).toContain('<span class="cv-helper-link__label">Codebase Researcher</span>');
  expect(html).toContain('aria-label="Codebase Researcher"');
  expect(html).not.toContain("https://github.com/manaflow-ai/cmux/commit/af37618c");
  expect(html).toContain('href="https://github.com/manaflow-ai/cmux/commit/9a8b7c6d"');
});

afterEach(() => {
  globalThis.localStorage?.clear();
  resetGithubRefs();
});

test("bare #1/#2 stay plain text when there is no relevant GitHub target", () => {
  // No repository at all.
  expect(hrefs("Option #1 and #2")).toEqual([]);
  // Same sentence after a PR ref: prose and huge magnitude drops do not carry over.
  expect(hrefs("PR cmux#87149: Fix #1 and #2")).toEqual(["https://github.com/manaflow-ai/cmux/pull/87149"]);
  expect(hrefs("cmux#87149, #1, #2")).toEqual(["https://github.com/manaflow-ai/cmux/pull/87149"]);
  // Standalone Markdown with a folder repo: same-text larger PR blocks bare #1/#2 even on a cold store.
  const sameText = [
    ...renderToStaticMarkup(
      <Markdown githubRepository="manaflow-ai/cmux">
        {"Landed manaflow-ai/cmux#87149. Steps: #1 verify, #2 merge."}
      </Markdown>,
    ).matchAll(/<a\b[^>]*href="([^"]+)"/g),
  ].map((match) => match[1]!);
  expect(sameText).toEqual(["https://github.com/manaflow-ai/cmux/pull/87149"]);
  // Standalone Markdown with allowBareFallback={false} (guessed mentionedRepository) never links bare #1/#2.
  const guessed = [
    ...renderToStaticMarkup(
      <Markdown githubRepository="manaflow-ai/cmux" allowBareFallback={false}>
        {"Plan: #1 refactor, #2 test at abc1234."}
      </Markdown>,
    ).matchAll(/<a\b[^>]*href="([^"]+)"/g),
  ].map((match) => match[1]!);
  expect(guessed).toEqual(["https://github.com/manaflow-ai/cmux/commit/abc1234"]);
  // Standalone Markdown once the store knows the repo's PR scale blocks bare #1/#2, keeps #87150.
  observeText("earlier", "Merged manaflow-ai/cmux#87149");
  const warm = [
    ...renderToStaticMarkup(
      <Markdown githubRepository="manaflow-ai/cmux">{"Compare #1 and #2; #87150 is ready."}</Markdown>,
    ).matchAll(/<a\b[^>]*href="([^"]+)"/g),
  ].map((match) => match[1]!);
  expect(warm).toEqual(["https://github.com/manaflow-ai/cmux/pull/87150"]);
});
