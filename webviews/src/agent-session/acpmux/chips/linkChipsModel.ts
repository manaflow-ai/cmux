import type { ReactNode } from "react";
import { redactUrlText } from "./linkDisplay";

const GITHUB_REF = /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/(?:pull|issues)\/(\d+)\/?(?:[?#].*)?$/;

/// `owner/repo#N` for a GitHub pull request or issue address, else undefined.
export function githubRefLabel(href: string): string | undefined {
  const match = GITHUB_REF.exec(href);
  return match ? `${match[1]}#${match[2]}` : undefined;
}

/// A pull request's or issue's own title from GitHub's page title ("Fix the thing by leo ·
/// Pull Request #12 · owner/repo · GitHub") for its hover card, or undefined when cmux has no
/// title for it.
export function githubRefTitle(page: string | undefined): string | undefined {
  if (!page) return undefined;
  const title = page
    .split(" · ")[0]!
    .replace(/ by [\w-]+$/, "")
    .trim();
  return title && !/^(GitHub|Pull Request|Issue)\b/.test(title) ? title : undefined;
}

/// A web link's words: its address itself (a bare URL in a reply, or an autolink) with no secret in it.
export function urlChipWords(href: string, words: ReactNode): ReactNode {
  const bare = typeof words === "string" && (words === href || /^[a-z][\w+.-]*:\/\//i.test(words));
  return bare ? redactUrlText(words) : words;
}

/// A file id only its provider opens, shortened.
export const foreignFileLabel = (id: string): string => (id.length > 20 ? `${id.slice(0, 16)}…` : id);
