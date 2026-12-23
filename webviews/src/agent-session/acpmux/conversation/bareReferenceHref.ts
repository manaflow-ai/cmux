// Where a bare `#N` links: the repository this chat's known references say (githubRefsStore.ts), else nothing.
import { resolveBare } from "../../../githubRefsStore";
import type { ReferenceScope } from "./bareReferences";

/// `href`: outside a transcript (no chat to ask), the address the caller's own text named for it.
export function bareReferenceHref(
  scope: ReferenceScope | null,
  number: number,
  href: string | undefined,
): string | undefined {
  if (!scope) return href;
  const repository = resolveBare(scope.evidence.chat, number, scope.end);
  return repository && `https://github.com/${repository}/pull/${number}`;
}
