// l10n-allow-file: public gallery sample prose, not shipped UI.
import { Markdown } from "../../agent-session/acpmux/conversation/Markdown";

export type GithubRefLook = "before" | "chip" | "plain-link" | "link-card";

// A reply like the one Leo pointed at (2026-11-07), with the other forms a reply names a pull request by.
const REPLY = [
  "Shipped this morning:",
  "",
  "- Relay deploy (cmux#54): live on the canary ring.",
  "- Quota guard: cmux#37758; notes in acme/notes#1234.",
  "- Upstream fix: acme/widgets#9.",
  // A repository named before the number is that repository's, never the folder's (Leo 2026-12-05:
  // "wrong repo attribution"); a name no repository here has stays text.
  "- Workspace: acme/leo-workspace #19225 linked; leo-workspace #19226 stays text here.",
  "",
  "Still text: `cmux#1` in code, C#, F#7, color #123456 and issue #1 of 3.",
].join("\n");

/// The real reply renderer; `look` only restyles the reference it draws (githubRefLinks.gallery.css).
export function GithubRefLinksPreview({ look }: { look: GithubRefLook }) {
  return (
    <div className={`github-ref-preview is-${look}`}>
      <Markdown>{REPLY}</Markdown>
    </div>
  );
}
