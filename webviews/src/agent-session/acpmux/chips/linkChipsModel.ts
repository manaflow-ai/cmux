const GITHUB_REF = /^https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/(?:pull|issues)\/(\d+)\/?(?:[?#].*)?$/;
const GITHUB_AUTHOR_SUFFIX_RE = / by [\w-]+$/;
const GITHUB_GENERIC_TITLE_RE = /^(GitHub|Pull Request|Issue)\b/;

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
  const sep = page.indexOf(" · ");
  const head = sep < 0 ? page : page.slice(0, sep);
  const title = head.replace(GITHUB_AUTHOR_SUFFIX_RE, "").trim();
  return title && !GITHUB_GENERIC_TITLE_RE.test(title) ? title : undefined;
}
