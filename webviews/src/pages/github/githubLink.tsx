// A link in a pull request's body or comment: it opens through the host only when it is https, on
// the person's click (GitHubMarkdown.tsx and githubHTML.tsx draw them).
import type { ReactNode } from "react";
import { WithFacts } from "../../agent-session/acpmux/chips/FactsHoverCard";

export type Open = (url: string) => void;

const HTTPS_SCHEME_RE = /^https:/i;
// Punycode-safe fast path for canonical lowercase ASCII https URLs whose `.href` is invariant under WHATWG URL parsing.
const FAST_HTTPS_URL_RE =
  /^https:\/\/(?:(?!xn--)[a-z0-9-]+(?:\.(?!xn--)[a-z0-9-]+)*\.(?!xn--)[a-z][a-z0-9-]*)(?::([1-9]\d{0,4}))?\/[A-Za-z0-9\-._~!$&()*+,;=:@/%]*(?:\?[A-Za-z0-9\-._~!$&()*+,;=:@/?%]*)?(?:#[A-Za-z0-9\-._~!$&()*+,;=:@/?%]*)?$/;

/** `href` when the page may open it: an absolute https link. */
export function openableLink(href: string): string | undefined {
  if (!href.includes("/.") && !href.includes("%2e") && !href.includes("%2E")) {
    const fast = FAST_HTTPS_URL_RE.exec(href);
    if (fast) {
      const portStr = fast[1];
      if (portStr === undefined) return href;
      const port = Number(portStr);
      if (port <= 65_535 && port !== 443) return href;
    }
  }
  let start = 0;
  while (start < href.length && href.charCodeAt(start) <= 32) start += 1;
  if (
    !HTTPS_SCHEME_RE.test(start > 0 ? href.slice(start) : href) &&
    !href.includes("\t") &&
    !href.includes("\n") &&
    !href.includes("\r")
  ) {
    return undefined;
  }
  try {
    const url = new URL(href);
    return url.protocol === "https:" ? url.href : undefined;
  } catch {
    return undefined;
  }
}

export function Link({ href, open, children }: { href: string; open: Open; children: ReactNode }) {
  const url = openableLink(href);
  if (!url) return <span className="gh-md-link">{children}</span>;
  return (
    <WithFacts facts={[{ value: url, code: true }]}>
      {(facts) => (
        <a
          {...facts}
          className="gh-md-link"
          href={url}
          onClick={(event) => {
            event.preventDefault();
            open(url);
          }}
        >
          {children}
        </a>
      )}
    </WithFacts>
  );
}
