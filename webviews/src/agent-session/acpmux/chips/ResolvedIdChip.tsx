// An Actions run or a commit a reply names with no repository of its own: linked at once to the
// repository its words point at (conversation/proseIds.ts), then moved in place to the one the
// host found it in (githubIdStore.ts). When two or more repositories have it, the hover card
// lists each.
import { useContext, type ReactNode } from "react";
import { KNOWN_REPOSITORIES } from "../../../githubReferences";
import { ReferenceScopeContext } from "../conversation/bareReferences";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";
import {
  candidateRepositories,
  repositoryOf,
  resolvedHref,
  useIdResolution,
  type IdKind,
} from "./githubIdStore";

export function ResolvedIdChip({
  kind,
  id,
  href,
  repository,
  quiet = false,
  children,
}: {
  kind: IdKind;
  id: string;
  /** The heuristic's link; none for a commit no repository was guessed for. */
  href?: string;
  /** The chat's repository, if any. */
  repository?: string;
  /** An agent's commit: the quiet `cv-sha` link, not a chip. */
  quiet?: boolean;
  children: ReactNode;
}) {
  const scope = useContext(ReferenceScopeContext);
  // The heuristic's repository, the chat's, the ones the app knows, then the ones the chat linked
  // (latest first): no repository is named here that the chat or the app did not already name.
  const repos = candidateRepositories(href && repositoryOf(href), [
    repository,
    ...KNOWN_REPOSITORIES,
    ...(scope?.evidence.linked ?? []),
  ]);
  const answer = useIdResolution(kind, id, repos);
  // With no guess, the first repository that has it links it.
  const shown = href ? resolvedHref(href, answer) : answer?.candidates[0]?.url;
  if (quiet || !shown)
    return shown ? (
      <a className="cv-sha" href={shown} rel="noreferrer">
        {children}
      </a>
    ) : (
      <span className="cv-sha">{children}</span>
    );
  return (
    <UrlChip
      href={shown}
      reference={kind === "run"}
      icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
      candidates={answer && answer.candidates.length > 1 ? answer.candidates : undefined}
    >
      {children}
    </UrlChip>
  );
}
