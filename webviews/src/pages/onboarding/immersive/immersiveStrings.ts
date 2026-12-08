// The immersive onboarding's strings: the onboarding page's table (Localizable.xcstrings beside
// main.tsx, generated/strings.json), handed down from `ImmersiveOnboardingRoot` so every stage
// follows the app's language live (main.tsx draws the root through renderLocalized).
import { createContext, useContext } from "react";
import type { Strings } from "../../shared/i18n";

export const ImmersiveStringsContext = createContext<Strings | null>(null);

/** The immersive onboarding's strings; only inside `ImmersiveOnboardingRoot`. */
export function useImmersiveStrings(): Strings {
  const strings = useContext(ImmersiveStringsContext);
  if (!strings) throw new Error("useImmersiveStrings outside ImmersiveOnboardingRoot");
  return strings;
}
