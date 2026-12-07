import type { Metadata } from "next";
import { Suspense } from "react";
import { OnboardingPageClient } from "./onboarding-client";

export const metadata: Metadata = {
  title: "Interactive Onboarding — cmux",
  description:
    "Experience cmux NEXT's interactive onboarding right in your browser: live agent diffs, workspace shortcuts, Browser Use, Computer Use, notifications, and personalization.",
};

export default function OnboardingPage() {
  return (
    <Suspense
      fallback={
        <div
          style={{
            position: "fixed",
            inset: 0,
            background: "#08090e",
          }}
        />
      }
    >
      <OnboardingPageClient />
    </Suspense>
  );
}
