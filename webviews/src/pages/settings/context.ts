import {
  createContext,
  useContext,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type Dispatch,
  type SetStateAction,
} from "react";
import type { AnyRouter } from "@tanstack/react-router";
import type { ManagedInfo, RowNoteData } from "./ops";
import { HARNESS_PLACEMENT_KEY } from "../../ui/harnessPlacement";
import { managedOf, valueOf, type RowError, type SettingsState, type SettingsStore } from "./store";

export type SettingsContextValue = { store: SettingsStore; router: AnyRouter };

export const SettingsContext = createContext<SettingsContextValue | null>(null);

function useSettingsContext(): SettingsContextValue {
  const value = useContext(SettingsContext);
  if (!value) throw new Error("SettingsContext is missing");
  return value;
}

export function useStore(): SettingsStore {
  return useSettingsContext().store;
}

export function useSettingsRouter(): AnyRouter {
  return useSettingsContext().router;
}

/**
 * The page's state: the settings cache (TanStack Query) and the page's UI state, composed by the
 * store. One subscription; the component renders when any part changes. The store decides when to
 * fetch (start, the owner's change events, a section that needs its part), so a mount never reads.
 */
export function useSettingsState(): SettingsState {
  const store = useStore();
  return useSyncExternalStore(store.subscribe, store.getSnapshot, store.getSnapshot);
}

/** `key`'s value while a preview of it shows (a slider mid-drag), else undefined (store.liveValue). */
export function useLiveValue(key: string | null): unknown {
  const store = useStore();
  const read = () => (key === null ? undefined : store.liveValue(key));
  return useSyncExternalStore(store.subscribeLive, read, read);
}

/**
 * The part of the page's state `select` picks; the component renders only when `equal` says that
 * part changed (a write to one key renders that key's row, not every row on the page).
 */
export function useSettingsSelector<T>(
  select: (state: SettingsState) => T,
  equal: (a: T, b: T) => boolean = Object.is,
): T {
  const store = useStore();
  const last = useRef<{ state: SettingsState; select: (state: SettingsState) => T; value: T } | null>(null);
  const read = () => {
    const state = store.getSnapshot();
    const previous = last.current;
    if (previous && previous.state === state && previous.select === select) return previous.value;
    const picked = select(state);
    const value = previous && equal(previous.value, picked) ? previous.value : picked;
    last.current = { state, select, value };
    return value;
  };
  return useSyncExternalStore(store.subscribe, read, read);
}

const isDevBuild = (state: SettingsState) => state.host?.dev_build === true;

/** Whether the host is a DEV build (its DEV-only categories show). */
export function useDevBuild(): boolean {
  return useSettingsSelector(isDevBuild);
}

/**
 * A card's host state that outlives the card: a section visited again draws the card's last answer
 * in its first frame, not its loading line, and the card's own mount read replaces it when it
 * lands. Before the first answer it is null, as a plain `useState(null)` is. `card` is the card's
 * fixed name, so the store holds one entry per card.
 */
export function useCardMemory<T>(card: string): [T | null, Dispatch<SetStateAction<T | null>>] {
  const store = useStore();
  const [account] = useState(() => store.cardAccount());
  const [state, setState] = useState<T | null>(() => store.recallCard<T | null>(card) ?? null);
  useEffect(() => {
    store.rememberCard(card, account, state);
  }, [store, card, account, state]);
  return [state, setState];
}

/** What one setting's row shows. */
export type RowState = {
  value: unknown;
  customized: boolean;
  managed: ManagedInfo | null;
  diagnostics: string[] | undefined;
  notes: RowNoteData[] | undefined;
  error: RowError | undefined;
  connected: boolean;
  readable: boolean;
};

/** One row's state; the row renders only when one of these parts changes. */
export function useRowState(key: string): RowState {
  return useSettingsSelector(
    (state): RowState => ({
      value: valueOf(state, key),
      customized: state.rows.get(key)?.customized ?? false,
      managed: managedOf(state, key),
      diagnostics: state.diagnostics.get(key),
      notes: state.notes.get(key),
      error: state.errors.get(key),
      connected: state.connected,
      readable: state.readable && (key !== HARNESS_PLACEMENT_KEY || state.host !== null),
    }),
    shallowEqual,
  );
}

export function shallowEqual<T extends object>(a: T, b: T): boolean {
  for (const key in a) if (!Object.is(a[key], b[key])) return false;
  return true;
}
