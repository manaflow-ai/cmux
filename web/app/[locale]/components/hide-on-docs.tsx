"use client";

import { useSelectedLayoutSegments } from "next/navigation";
import type { ReactNode } from "react";

/**
 * Hides shared landing chrome on docs routes (`/docs` and `/next/docs`). Both
 * docs layouts render the footer inside their content column so the fixed
 * sidebar never overlaps it.
 */
export function HideOnDocs({ children }: { children: ReactNode }) {
  const segments = useSelectedLayoutSegments();
  const isDocs =
    segments[0] === "docs" || (segments[0] === "next" && segments[1] === "docs");
  return isDocs ? null : children;
}
