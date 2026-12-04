import { createContext } from "react";

/// True where the composer's machine chip draws the chat's place choices itself (machine/MachineChip.tsx): the
/// place chip beside it draws nothing, so the row never shows two chips that both say where the chat runs (Leo,
/// 2026-12-04, of "cosmic-gray ▾" and "Local ▾" side by side: "oh shit lmao what is this").
export const PlaceInMachineChip = createContext(false);
