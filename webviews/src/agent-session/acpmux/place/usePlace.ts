import { useMemo } from "react";
import { cloudV2Mover, cloudV2Retry, cloudV2SetMode } from "../cloudV2Place";
import { useHeaderState } from "../header/headerState";
import type { PlaceMode } from "./placeModel";

/// What the place controls ask of Cloud v2 (cloudV2Place.ts). Drawing only.
export interface PlaceActions {
  setMode(mode: PlaceMode): void;
  setPriority(priority: "high" | "normal"): void;
  cancel(): void;
  retry(): void;
}

/// What only the page knows of what a move carries: the prompts queued behind the turn and an unsent
/// draft.
export interface PlaceClaims {
  readonly queued: number;
  readonly hasDraft: boolean;
}

/// The Cloud v2 place calls bound to `session`.
export function placeActions(session: string, say?: (text: string) => void, _claims?: () => PlaceClaims): PlaceActions {
  const runV2 = (action: () => Promise<boolean>) => {
    if (!cloudV2Mover()) return;
    void action().catch((error: unknown) => say?.(error instanceof Error ? error.message : String(error)));
  };
  return {
    setMode: (mode) => runV2(() => cloudV2SetMode(session, mode)),
    setPriority: () => undefined,
    cancel: () => undefined,
    retry: () => runV2(() => cloudV2Retry(session)),
  };
}

/// The chat's place from `pane.tabState`, and its actions.
export function usePlace(session: string | undefined, say?: (text: string) => void) {
  const { place, evacuate } = useHeaderState();
  const actions = useMemo(() => (session ? placeActions(session, say) : undefined), [session, say]);
  return { place, evacuate, actions };
}
