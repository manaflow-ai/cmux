// l10n-allow-file: debug fixture messages, not shipped UI.
// A turn whose reply links a pull request on a synthetic page, for `debug.agent_pane seed_rows` with
// `fixture: "link"`: a capture clicks the link and shows where it opens (cmux#28544). The page is
// example.com, so a still never shows a live GitHub page with real people's names on it.
import type { AcpmuxRow } from "./model";

/// The pull request page the reply links.
export const LINKED_PAGE = "https://example.com/pull/4321";
/// `fixture: "github-link"`: a github.com pull request link, for checking where a chat's pull
/// request link opens (`browser.openPullRequestsInGitHubPage`, cmux#40889). Not for stills.
export const LINKED_GITHUB_PULL_REQUEST = "https://github.com/manaflow-ai/cmux/pull/37660";

export function linkRows(at: number, page: string = LINKED_PAGE): AcpmuxRow[] {
  return [
    { id: "link-ask", version: 1, at, kind: "user", text: "Open the pull request for the right pane fix" },
    {
      id: "link-reply",
      version: 1,
      at: at + 3_000,
      kind: "assistant",
      text: `The fix is up for review: [Reuse the pane on the right](${page}).`,
    },
    { id: "link-summary", version: 1, at: at + 3_000, kind: "turnSummary", durationMs: 3_000, toolCount: 0 },
  ] as AcpmuxRow[];
}

/// `fixture: "sources"`: one turn whose Session Info Sources holds every kind a row opens (cmux#66270): a
/// pull request, a github.com page, a local page, a cmux app link, a file outside the chat's folder it
/// read, and more web pages than the list shows, so its Show more folds. For a capture that clicks
/// each row and its fold in a tagged build.
export const SOURCES_FIXTURE_LINKS = [
  "https://github.com/manaflow-ai/cmux/pull/66144",
  "https://github.com/manaflow-ai/cmux/blob/main/README.md",
  "http://127.0.0.1:17399/",
  "cmux://agent/claude/9b2f4c1e-5d7a-4e3b-8c6f-1a2b3c4d5e6f",
  "https://example.com/a",
  "https://example.com/b",
  "https://example.com/c",
] as const;
/// The file the fixture's turn read, outside any chat folder.
export const SOURCES_FIXTURE_FILE = "/tmp/cmux-66270/accent.png";

export function sourcesRows(at: number): AcpmuxRow[] {
  return [
    { id: "sources-ask", version: 1, at, kind: "user", text: "Collect what the fix touched" },
    {
      id: "sources-read",
      version: 1,
      at: at + 1_000,
      kind: "activity",
      toolCount: 1,
      items: [
        {
          kind: "tool",
          text: "Read",
          tool: {
            id: "sources-read-file",
            title: `Read ${SOURCES_FIXTURE_FILE}`,
            kind: "read",
            status: "completed",
            locations: [{ path: SOURCES_FIXTURE_FILE }],
          },
        },
      ],
    },
    {
      id: "sources-reply",
      version: 1,
      at: at + 3_000,
      kind: "assistant",
      text: SOURCES_FIXTURE_LINKS.join("\n"),
    },
    { id: "sources-summary", version: 1, at: at + 3_000, kind: "turnSummary", durationMs: 3_000, toolCount: 1 },
  ] as AcpmuxRow[];
}
