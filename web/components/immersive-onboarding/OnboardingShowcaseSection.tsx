"use client";

import React, { useState } from "react";
import { Link } from "@/i18n/navigation";
import { ImmersiveOnboardingWeb } from "./ImmersiveOnboardingWeb";

export function OnboardingShowcaseSection() {
  const [expanded, setExpanded] = useState(false);

  return (
    <section className="mb-16">
      <div className="flex flex-wrap items-baseline justify-between gap-3 mb-4">
        <h2 className="text-base font-medium">Interactive walkthrough</h2>
        <div className="flex items-center gap-2">
          <button
            type="button"
            onClick={() => setExpanded(true)}
            className="text-xs font-medium text-muted hover:text-foreground transition-colors cursor-pointer px-2.5 py-1 rounded-md border border-border bg-background/60"
          >
            Expand fullscreen
          </button>
          <Link
            href="/onboarding"
            className="text-xs font-medium text-muted hover:text-foreground transition-colors px-2.5 py-1 rounded-md border border-border bg-background/60"
            style={{ textDecoration: "none" }}
          >
            Open /onboarding ↗
          </Link>
        </div>
      </div>

      {!expanded ? (
        <div
          className="relative left-1/2 -translate-x-1/2 w-[min(1100px,100vw_-_3rem)] overflow-hidden rounded-2xl border border-white/10 shadow-[0_24px_80px_rgba(0,0,0,0.45)]"
          style={{ height: "min(780px, 84vh)", minHeight: 620, background: "#08090e" }}
        >
          <ImmersiveOnboardingWeb fullscreen={false} />
        </div>
      ) : (
        <ImmersiveOnboardingWeb fullscreen onExit={() => setExpanded(false)} />
      )}
    </section>
  );
}
