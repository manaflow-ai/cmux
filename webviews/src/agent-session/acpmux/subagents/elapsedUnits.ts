import { createContext } from "react";

/// Inside it, an `Elapsed` (Elapsed.tsx) draws each unit as its own span ("3h", " 57m", " 30s"), numbered by place
/// (`data-elapsed-place`, 0 for the leading unit), so a narrow row drops whole units from the end with CSS
/// ("3h 57m", then "3h"), never cutting a figure (the composer hat's crown, crownFit.ts). Each span is keyed by its
/// unit, so a tick still changes one text node in place.
export const ElapsedUnits = createContext(false);
