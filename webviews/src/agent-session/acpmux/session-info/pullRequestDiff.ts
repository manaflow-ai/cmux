// A pull request\x27s View diff (Session Info\x27s Changes and Sources rows): its Files tab\x27s address,
// which the App opens as the pull request\x27s diff in the diff viewer beside the chat, with no
// github.com page in between (WebPageTab.openGitHub, GitHubPageProvider.openFiles). Leo, 2026-11-05:
// "you want to see the diff? Boom, here\x27s a diff. ... We can know which one to give you."
import { callChipHost } from "../chips/host";

/// The App\x27s rule (AgentPaneReplyRequest.pullRequestURL): an owner and repository of at most 100
/// letters, digits, `_`, `.` or `-`, neither starting with `-` nor only dots.
const PULL_REQUEST =
  /^https:\/\/github\.com\/((?!-)[\w.-]{1,100})\/((?!-)[\w.-]{1,100})\/pull\/([1-9]\d{0,9})(?:\/[a-z]{1,20})?\/?$/;
const GITHUB_PREFIX = "https://github.com/";
const DIFF_URL_CACHE_LIMIT = 256;
const diffUrlCache = new Map<string, string | null>();

function isAllDots(segment: string): boolean {
  if (segment.charCodeAt(0) !== 46) return false;
  for (let i = 1; i < segment.length; i += 1) {
    if (segment.charCodeAt(i) !== 46) return false;
  }
  return true;
}

/// `url`\x27s Files tab (`https://github.com/<owner>/<repo>/pull/<n>/files`), undefined for anything
/// but a plain pull request link (an issue, a query, an anchor).
export function pullRequestDiffUrl(url: string | undefined): string | undefined {
  if (!url || url.length < 29 || !url.startsWith(GITHUB_PREFIX)) return undefined;
  const cached = diffUrlCache.get(url);
  if (cached !== undefined) return cached ?? undefined;
  let result: string | null = null;
  if (url.includes("/pull/", 19)) {
    const match = PULL_REQUEST.exec(url);
    if (match) {
      const owner = match[1]!;
      const repo = match[2]!;
      if (!isAllDots(owner) && !isAllDots(repo)) {
        result = url.endsWith("/files") ? url : `https://github.com/${owner}/${repo}/pull/${match[3]}/files`;
      }
    }
  }
  if (diffUrlCache.size >= DIFF_URL_CACHE_LIMIT) diffUrlCache.clear();
  diffUrlCache.set(url, result);
  return result ?? undefined;
}

/// Opens `diffUrl` (``pullRequestDiffUrl``) the way a link clicked in the chat opens: the chip host\x27s
/// `browser.openIn` with browserId `cmux`, which reaches the App\x27s GitHub route. Session Info\x27s own
/// open-beside (`pane.action preview`) opens a browser tab directly and would show the web page.
export function openPullRequestDiff(diffUrl: string): void {
  void callChipHost("browser.openIn", { url: diffUrl, browserId: "cmux" });
}

/// Opens a pull request, issue or commit the way a GitHub link clicked in the chat opens (the chip host\x27s
/// `browser.openIn` with browserId `cmux`): the App\x27s GitHub page for a plain pull request link where
/// it has one (WebPageTab.openGitHub, GitHubLink.page), else github.com in a cmux tab. Never the
/// `/files` form, which opens the diff viewer.
export function openOnGitHub(url: string): void {
  void callChipHost("browser.openIn", { url, browserId: "cmux" });
}
