// A bare `#N` in a reply or an agent's message: the pull request chip of the repository the
// transcript's evidence names (conversation/bareReferences.ts), not always the chat folder's.
// When N is a pull request in two or more of the candidates, the chip says whose it is
// (`leo-workspace#843`): the one whose title and branch its sentence matches best
// (referenceRank.ts, Leo 2026-12-05: "honestly cant we have fast semantic search?"), the others on
// hover.
import { useContext } from "react";
import {
  ReferenceScopeContext,
  candidateRepositories,
  chooseRepository,
  namedRepository,
  repositoryNamed,
} from "../conversation/bareReferences";
import { GitHubMark } from "../conversation/icons";
import { UrlChip } from "./LinkChips";
import { usePullRequestsExist } from "./referenceExistence";
import { rankRepositories, repositoriesNamedIn, useReferenceRankVersion } from "./referenceRank";
import { repositoryAliases } from "../../../githubReferences";

const address = (repository: string, number: number) => `https://github.com/${repository}/pull/${number}`;
const NO_URLS: readonly string[] = [];

/// `href` is the folder's (or the transcript's) address for the number: rule d's. Without one, or
/// when the number is out of every candidate's range (rule 4), the number is linked only when the
/// transcript names its repository.
///
/// `repositoryName`: the name written before the number (`leo-workspace #12`, githubReferences.ts
/// `named`), which no repository this machine knows has. It links only to the one repository of
/// that name the chat or its folder names; with none, or two, the words stay text (Leo 2026-12-05:
/// "wrong repo attribution", of "leo-workspace #19225" drawn as cmux#19225).
///
/// `sentence`: the sentence around the number (referenceRank.ts `sentenceAround`). A repository of
/// this machine's or the chat's it names (`hq #48596`, `Pause/wake in cmux-platform: #3448`) is a
/// candidate too, and it orders the candidates that have N.
export function BareReferenceChip({
  number,
  href,
  text,
  repositoryName,
  sentence,
}: {
  number: number;
  href?: string;
  text: string;
  repositoryName?: string;
  sentence?: string;
}) {
  // Draws again when the ranking's wasm loads or learns a pull request.
  useReferenceRankVersion();
  const scope = useContext(ReferenceScopeContext);
  const fallback = href && /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(href)?.[1];
  const named =
    repositoryName !== undefined
      ? repositoryNamed(repositoryName, fallback || undefined, scope)
      : namedRepository(number, scope);
  const ruled =
    !named && fallback && repositoryName === undefined ? candidateRepositories(fallback, scope, number) : [];
  const spoken =
    !named && fallback && repositoryName === undefined && sentence
      ? repositoriesNamedIn(sentence, [
          ...new Set([...repositoryAliases().values(), ...(scope?.evidence.linked ?? [])]),
        ])
      : [];
  const candidates = [
    ...ruled,
    ...spoken.filter((repo) => !ruled.some((kept) => kept.toLowerCase() === repo.toLowerCase())),
  ];
  // Rule d stands for the folder's repository alone, so one candidate is asked about only when the
  // folder's is out of range (rule 4) and the cache must say the chat's repository has N.
  const folderFirst = Boolean(fallback) && candidates[0] === fallback;
  const existing = usePullRequestsExist(
    candidates.length > (folderFirst ? 1 : 0) ? candidates.map((repository) => address(repository, number)) : NO_URLS,
  );
  const ruledChoice = named
    ? { repository: named, alternatives: [] }
    : candidates.length
      ? chooseRepository(candidates, existing, fallback || undefined)
      : undefined;
  const choice = ruledChoice?.alternatives.length && sentence ? ranked(ruledChoice, sentence, number) : ruledChoice;
  const ambiguous = Boolean(choice?.alternatives.length);
  if (!choice) return text;
  const chip = (
    <UrlChip
      href={address(choice.repository, number)}
      icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
    >
      {ambiguous ? `${choice.repository.split("/")[1]}#${number}` : text}
    </UrlChip>
  );
  if (!ambiguous) return chip;
  return (
    <span className="cv-bare-ref" title={choice.alternatives.map((repo) => `${repo}#${number}`).join("\n")}>
      {chip}
    </span>
  );
}

/** The candidates that have N, best match for `sentence` first; the transcript's order until the
 *  wasm has loaded, and for ties. */
function ranked(choice: { repository: string; alternatives: string[] }, sentence: string, number: number) {
  const found = [choice.repository, ...choice.alternatives];
  const order = rankRepositories(sentence, number, found);
  if (!order?.length) return choice;
  const all = [...order, ...found.filter((repo) => !order.includes(repo))];
  return { repository: all[0]!, alternatives: all.slice(1) };
}
