import { expect, mock, test } from "bun:test";
import { renderToString } from "react-dom/server";

mock.module("posthog-js", () => ({ default: { capture: () => undefined } }));
mock.module("next-intl", () => ({ useTranslations: () => (key: string) => (key === "viewOnGitHub" ? "View on GitHub" : key) }));

const { GitHubStarsBadge } = await import("../app/[locale]/components/github-stars");

// The star count arrives from a client fetch after hydration. The server HTML
// must already hold the badge's box (icon and a count slot of fixed width), or
// the header's right group grows when the count lands: a layout shift on every
// cold load (mobile header 80 px -> 150 px wide).
test("the server-rendered badge reserves its box before the star count loads", () => {
  const html = renderToString(<GitHubStarsBadge />);
  expect(html).toContain('href="https://github.com/manaflow-ai/cmux"');
  expect(html).toContain("<svg");
  expect(html).toContain('<span class="sr-only">View on GitHub</span>');
  expect(html).toMatch(/<span[^>]*class="[^"]*min-w-\[[^\]]+\][^"]*"[^>]*>/);
});
