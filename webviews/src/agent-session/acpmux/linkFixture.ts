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

/// `fixture: "link-kinds"`: one reply with every kind of link a chat draws, for the real-click check that each
/// opens (scripts/cmux-next/chat-link-click-live.py, https://github.com/manaflow-ai/cmux/issues/74662): a
/// github.com pull request, a plain web page, a cmux app link (Settings), a file path, and a heading link to a
/// loopback page, the shape of an agent report's `## [▶ Open dev build](http://127.0.0.1:17320/<tag>)` line
/// (scripts/cmux-next/chat-link-real-click.py clicks it with real pointer events).
export const LINK_KINDS = {
  heading: "http://127.0.0.1:17399/open-dev-build",
  github: LINKED_GITHUB_PULL_REQUEST,
  web: "https://example.com/docs/links",
  app: "cmux://settings/browser",
  file: "/tmp/cmux-chat-link-kinds.md",
} as const;

export function linkKindRows(at: number): AcpmuxRow[] {
  return [
    { id: "link-kinds-ask", version: 1, at, kind: "user", text: "Where are the links?" },
    {
      id: "link-kinds-reply",
      version: 1,
      at: at + 3_000,
      kind: "assistant",
      text: [
        `## [▶ Open dev build](${LINK_KINDS.heading})`,
        `The pull request: [Reuse the pane on the right](${LINK_KINDS.github}).`,
        `The page: [Link docs](${LINK_KINDS.web}).`,
        `The setting: [Browser settings](${LINK_KINDS.app}).`,
        `The notes: [link kinds](${LINK_KINDS.file}).`,
      ].join("\n\n"),
    },
    { id: "link-kinds-summary", version: 1, at: at + 3_000, kind: "turnSummary", durationMs: 3_000, toolCount: 0 },
  ] as AcpmuxRow[];
}
