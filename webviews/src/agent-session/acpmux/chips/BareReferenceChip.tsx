// A bare `#N` in a reply or an agent's message that its sentence did not name a repository for: the
// pull request chip of the repository this chat's known references say (githubRefsStore.ts, Rust
// cmux-github-refs): the one the chat named N with, else the chat folder's remote. With neither,
// the number stays text: a guess linked hq numbers to cmux pull requests nobody meant (Leo
// 2026-12-09: "like this became cmux instead of cmuxterm-hq for some reason").
import { useContext } from "react";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { inRepoRange, resolveBare } from "../../../githubRefsStore";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";

/// `repository` / `href`: outside a transcript (no chat to ask), the folder repository when the
/// number is plausible for its observed PR scale.
export function BareReferenceChip({
  number,
  repository: fallbackRepository,
  href,
  text,
}: {
  number: number;
  repository?: string;
  href?: string;
  text: string;
}) {
  const scope = useContext(ReferenceScopeContext);
  const repository = scope ? resolveBare(scope.evidence.chat, number, scope.end) : undefined;
  const fallback = scope
    ? undefined
    : fallbackRepository
      ? inRepoRange(fallbackRepository, number)
        ? `https://github.com/${fallbackRepository}/pull/${number}`
        : undefined
      : href;
  const link = repository ? `https://github.com/${repository}/pull/${number}` : fallback;
  if (!link) return text;
  return (
    <UrlChip href={link} icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}>
      {text}
    </UrlChip>
  );
}
