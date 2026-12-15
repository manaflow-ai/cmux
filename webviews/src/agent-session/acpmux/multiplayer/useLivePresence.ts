// The attached chat's live presence as a hook (LivePresence.tsx draws it), in a plain module so the component file
// exports only components and keeps Fast Refresh.
import { useSyncExternalStore } from "react";
import type { ChatPresence } from "./participants";
import { shownPresence } from "./livePresenceModel";

export type Props = { sessionId?: string; fallback?: ChatPresence };

export const useShown = ({ sessionId, fallback }: Props) => {
  const shown = useSyncExternalStore(shownPresence.subscribe, shownPresence.get, shownPresence.get);
  if (!shown) return fallback;
  return shown.sessionId === sessionId ? shown.presence : undefined;
};

export const useHasLivePresence = (props: Props): boolean => Boolean(useShown(props)?.viewing?.length);
