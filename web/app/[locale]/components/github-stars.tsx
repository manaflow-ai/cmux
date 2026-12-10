"use client";

import { useEffect, useState } from "react";
import posthog from "posthog-js";
import { useTranslations } from "next-intl";

const STARS_CACHE_TTL_MS = 300_000;
let cachedStars: number | null = null;
let cachedStarsFetchedAt = 0;
let pendingStarsRequest: Promise<number | null> | null = null;

function formatStars(count: number): string {
  if (count >= 1000) {
    const k = Number((count / 1000).toFixed(1));
    return `${k}k`;
  }
  return String(count);
}

function hasFreshStarsCache() {
  return (
    cachedStars !== null &&
    Date.now() - cachedStarsFetchedAt < STARS_CACHE_TTL_MS
  );
}

function loadGitHubStars(): Promise<number | null> {
  if (hasFreshStarsCache()) {
    return Promise.resolve(cachedStars);
  }

  if (pendingStarsRequest) {
    return pendingStarsRequest;
  }

  // A hung request would leave the count slot empty, so give up after a
  // few seconds and let the slot collapse.
  pendingStarsRequest = fetch("/api/github-stars", { signal: AbortSignal.timeout(6000) })
    .then((response) => response.json())
    .then((data) => {
      if (data.stars != null) {
        cachedStars = data.stars;
        cachedStarsFetchedAt = Date.now();
        return data.stars;
      }

      return cachedStars;
    })
    .catch(() => cachedStars)
    .finally(() => {
      pendingStarsRequest = null;
    });

  return pendingStarsRequest;
}

const GITHUB_ICON = (
  <svg
    width="16"
    height="16"
    viewBox="0 0 24 24"
    fill="currentColor"
    aria-hidden="true"
  >
    <path d="M12 0C5.37 0 0 5.37 0 12c0 5.31 3.435 9.795 8.205 11.385.6.105.825-.255.825-.57 0-.285-.015-1.23-.015-2.235-3.015.555-3.795-.735-4.035-1.41-.135-.345-.72-1.41-1.23-1.695-.42-.225-1.02-.78-.015-.795.945-.015 1.62.87 1.845 1.23 1.08 1.815 2.805 1.305 3.495.99.105-.78.42-1.305.765-1.605-2.67-.3-5.46-1.335-5.46-5.925 0-1.305.465-2.385 1.23-3.225-.12-.3-.54-1.53.12-3.18 0 0 1.005-.315 3.3 1.23.96-.27 1.98-.405 3-.405s2.04.135 3 .405c2.295-1.56 3.3-1.23 3.3-1.23.66 1.65.24 2.88.12 3.18.765.84 1.23 1.905 1.23 3.225 0 4.605-2.805 5.625-5.475 5.925.435.375.81 1.095.81 2.22 0 1.605-.015 2.895-.015 3.3 0 .315.225.69.825.57A12.02 12.02 0 0 0 24 12c0-6.63-5.37-12-12-12z" />
  </svg>
);

export function GitHubStarsBadge({
  location = "stars_badge",
  className,
}: {
  location?: string;
  className?: string;
} = {}) {
  const t = useTranslations("common");
  const [stars, setStars] = useState<number | null>(() => cachedStars);
  // The count slot keeps its width while the count loads, and collapses only
  // when the fetch settles with no count.
  const [unavailable, setUnavailable] = useState(false);
  const classes = `inline-flex items-center gap-1.5 pr-1 text-sm text-muted hover:text-foreground transition-colors ${className ?? ""}`;

  useEffect(() => {
    let cancelled = false;

    loadGitHubStars().then((nextStars) => {
      if (cancelled) return;
      if (nextStars != null) setStars(nextStars);
      else setUnavailable(true);
    });

    return () => {
      cancelled = true;
    };
  }, []);

  // The count comes from a client fetch, so the server HTML renders the badge
  // with an empty count slot of fixed width: the header keeps its layout when
  // the number lands instead of growing (a layout shift on every cold load).
  return (
    <a
      href="https://github.com/manaflow-ai/cmux"
      target="_blank"
      rel="noopener noreferrer"
      onClick={() =>
        posthog.capture("cmuxterm_github_clicked", { location })
      }
      className={classes}
    >
      {GITHUB_ICON}
      <span className="sr-only">{t("viewOnGitHub")}</span>
      {stars === null && unavailable ? null : (
        <span className="inline-flex min-w-[5ch] items-center text-xs tabular-nums">
          {stars === null ? (
            // A faint bar holds the slot while the count loads, so it never
            // reads as a stray gap beside the icon.
            <span
              aria-hidden="true"
              className="inline-block h-2 w-[3.5ch] animate-pulse rounded-full bg-current opacity-25"
            />
          ) : (
            formatStars(stars)
          )}
        </span>
      )}
    </a>
  );
}
