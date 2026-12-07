"use client";

import React from "react";
import { useSearchParams } from "next/navigation";
import { useRouter } from "@/i18n/navigation";
import { ImmersiveOnboardingWeb } from "@/components/immersive-onboarding/ImmersiveOnboardingWeb";

export function OnboardingPageClient() {
  const router = useRouter();
  const searchParams = useSearchParams();

  const stageParam = searchParams.get("stage");
  const initialStageIndex = stageParam !== null && !Number.isNaN(Number(stageParam))
    ? Math.max(0, Math.min(6, Number(stageParam)))
    : 0;
  const showDevScrubber = searchParams.get("dev") === "1";

  return (
    <ImmersiveOnboardingWeb
      fullscreen
      initialStageIndex={initialStageIndex}
      showDevScrubber={showDevScrubber}
      onExit={() => router.push("/next")}
    />
  );
}
