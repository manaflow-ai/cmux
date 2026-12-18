// A bare `#N` in a reply or an agent's message: the pull request chip of the repository the
// transcript's evidence names (conversation/bareReferences.ts), not always the chat folder's.
// When N is a pull request in two or more of the candidates, the chip says whose it is
// (`dev-notes#843`).
import { useContext } from "react";
import {
  ReferenceScopeContext,
  candidateRepositories,
  chooseRepository,
  namedRepository,
  ownerCandidates,
  repositoryNamed,
} from "../conversation/bareReferences";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";
import { usePullRequestsExist } from "./referenceExistence";

const address = (repository: string, number: number) => `https://github.com/${repository}/pull/${number}`;
const NO_URLS: readonly string[] = [];

/// `href` is the folder's (or the transcript's) address for the number: rule d's. Without one, or
/// when the number is out of every candidate's range (rule 4), the number is linked only when the
/// transcript names its repository.
///
/// `repositoryName`: the name written before the number (`dev-notes #12`, githubReferences.ts
/// `named`), which no repository this machine knows has. It links only to the one repository of
/// that name the chat or its folder names; with none, or two, the words stay text (Leo 2026-12-05:
/// "wrong repo attribution", of "dev-notes #19225" drawn as cmux#19225). A name none of those has
/// (`cmux-infra#1470`) asks `owner/name` under the person's owners (bareReferences.ts rule 6).
///
/// `hints`: the repositories its own text and message name (rule 7), asked before the folder's.
export function BareReferenceChip({
  number,
  href,
  text,
  repositoryName,
  hints = [],
}: {
  number: number;
  href?: string;
  text: string;
  repositoryName?: string;
  hints?: readonly (string | undefined)[];
}) {
  const scope = useContext(ReferenceScopeContext);
  const fallback = href && /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(href)?.[1];
  const named =
    repositoryName !== undefined
      ? repositoryNamed(repositoryName, fallback || undefined, scope)
      : namedRepository(number, scope);
  const hinted = hints.some(Boolean);
  const candidates = named
    ? []
    : repositoryName !== undefined
      ? // `word #N` whose word no repository has may be prose ("its follow-ups #74561"): after the
        // owners' repositories of that name, the one named nearest before it, confirmed (rule 7).
        [
          ...ownerCandidates(repositoryName, fallback || undefined, scope),
          ...(text.includes(" ") && hints[0] ? [hints[0]] : []),
        ]
      : fallback || hinted
        ? candidateRepositories(fallback || undefined, scope, number, hints)
        : [];
  // Rule d stands for the folder's repository alone, so one candidate is asked about only when the
  // folder's is out of range (rule 4) and the cache must say the chat's repository has N.
  const folderFirst = Boolean(fallback) && candidates[0] === fallback;
  const existing = usePullRequestsExist(
    candidates.length > (folderFirst ? 1 : 0) ? candidates.map((repository) => address(repository, number)) : NO_URLS,
  );
  // A guessed owner (rule 6) links only to a repository the cache says has N: no fallback.
  const choice = named
    ? { repository: named, alternatives: [] }
    : candidates.length
      ? chooseRepository(candidates, existing, repositoryName !== undefined ? null : fallback || null)
      : undefined;
  const ambiguous = Boolean(choice?.alternatives.length);
  if (!choice) return text;
  // A prose word before the number ("its follow-ups #74561") stays prose: only `#N` is the chip.
  const prose =
    repositoryName !== undefined &&
    text.includes(" ") &&
    choice.repository.split("/")[1]?.toLowerCase() !== repositoryName.toLowerCase();
  const chip = (
    <UrlChip
      href={address(choice.repository, number)}
      icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
    >
      {ambiguous ? `${choice.repository.split("/")[1]}#${number}` : prose ? `#${number}` : text}
    </UrlChip>
  );
  return prose ? (
    <>
      {text.slice(0, text.lastIndexOf("#"))}
      {chip}
    </>
  ) : (
    chip
  );
}
