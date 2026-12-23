// Where a bare `#N` links: the repository this chat's known references say (githubRefsStore.ts), else nothing.
import { inRepoRange, resolveBare } from "../../../githubRefsStore";
import type { ReferenceScope } from "./bareReferences";

const pull = (repository: string, number: number) => `https://github.com/${repository}/pull/${number}`;

/// `repository` / `href`: outside a transcript (no chat to ask), the folder repository when the
/// number is plausible for its observed PR scale, else the address the caller's own text named for it.
export function bareReferenceHref(
  scope: ReferenceScope | null,
  number: number,
  { repository, href }: { repository?: string; href?: string } = {},
): string | undefined {
  if (scope) {
    const named = resolveBare(scope.evidence.chat, number, scope.end);
    return named && pull(named, number);
  }
  if (!repository) return href;
  return inRepoRange(repository, number) ? pull(repository, number) : undefined;
}
