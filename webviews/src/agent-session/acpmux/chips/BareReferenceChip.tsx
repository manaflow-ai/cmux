// A bare `#N` in a reply or an agent's message that its sentence did not name a repository for: the
// pull request chip of the repository this chat's known references say (githubRefsStore.ts, Rust
// cmux-github-refs): the one the chat named N with, else the chat folder's remote. With neither,
// the number stays text: a guess linked hq numbers to cmux pull requests nobody meant (Leo
// 2026-12-09: "like this became cmux instead of cmuxterm-hq for some reason").
import { useContext } from "react";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { resolveBare } from "../../../githubRefsStore";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";

/// `href`: outside a transcript (no chat to ask), the address the caller's own text named for it.
export function BareReferenceChip({ number, href, text }: { number: number; href?: string; text: string }) {
  const scope = useContext(ReferenceScopeContext);
  const repository = scope ? resolveBare(scope.evidence.chat, number, scope.end) : undefined;
  const link = repository ? `https://github.com/${repository}/pull/${number}` : scope ? undefined : href;
  if (!link) return text;
  return (
    <UrlChip href={link} icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}>
      {text}
    </UrlChip>
  );
}
