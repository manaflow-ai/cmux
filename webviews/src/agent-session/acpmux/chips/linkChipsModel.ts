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

const GITHUB_PAGE = /^https:\/\/(?:www\.)?github\.com\/([A-Za-z0-9_][\w.-]*)(?:\/([A-Za-z0-9_][\w.-]*))?(?:\/([^?#]*))?(?:[?#].*)?$/;
// Top-level GitHub paths that are pages of the site, never an owner's profile.
const GITHUB_SITE_PATHS = new Set([
  "about", "login", "logout", "settings", "notifications", "pulls", "issues", "search", "marketplace",
  "orgs", "sponsors", "explore", "topics", "features", "pricing", "enterprise", "new", "codespaces",
]);

/// What a GitHub address that is no pull request or issue is, in words that need no translation, for
/// the hover card's title when cmux has no page title for it (Leo 2026-12-05: "i feel like we're not
/// heuristic-ing the github links and previews well enough sometimes?", on a card that said
/// "github.com" over an Actions run's address). `owner/repo · Actions #47442234064` for a run (or its
/// job), `owner/repo@1a2b3c4` for a commit, `owner/repo · path/to/file.rs` for a file or folder,
/// `owner/repo · main...feature` for a comparison, `owner/repo · v1.2` for a release, `owner/repo#12`
/// for a discussion, `owner/repo` for the repository and a tab of it, `owner` for a profile. Undefined
/// for anything else (a pull request or issue has its own card; so has a page of GitHub itself).
export function githubPageTitle(href: string): string | undefined {
  const match = GITHUB_PAGE.exec(href);
  if (!match) return undefined;
  const [, owner, repoName, rest = ""] = match;
  if (!repoName) return GITHUB_SITE_PATHS.has(owner!.toLowerCase()) ? undefined : owner;
  if (GITHUB_SITE_PATHS.has(owner!.toLowerCase())) return undefined;
  const repo = `${owner}/${repoName.replace(/\.git$/, "")}`;
  const parts = rest.split("/").filter(Boolean).map(safeDecode);
  const [section, a, b] = parts;
  switch (section) {
    case undefined:
      return repo;
    case "actions":
      if (a === "runs" && b && /^\d+$/.test(b)) return `${repo} · Actions #${b}`;
      if (a === "workflows" && b) return `${repo} · ${b}`;
      return `${repo} · Actions`;
    case "runs":
      return a && /^\d+$/.test(a) ? `${repo} · Actions #${a}` : repo;
    case "commit":
    case "commits":
      return section === "commit" && a && /^[0-9a-f]{7,40}$/i.test(a) ? `${repo}@${a.slice(0, 7)}` : repo;
    case "blob":
    case "tree":
    case "blame":
    case "raw": {
      const path = parts.slice(2).join("/");
      return path ? `${repo} · ${path}` : a ? `${repo} · ${a}` : repo;
    }
    case "compare":
      return a ? `${repo} · ${parts.slice(1).join("/")}` : repo;
    case "releases":
      return a === "tag" && b ? `${repo} · ${b}` : repo;
    case "discussions":
      return a && /^\d+$/.test(a) ? `${repo}#${a}` : repo;
    default:
      return repo;
  }
}

function safeDecode(text: string): string {
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}
