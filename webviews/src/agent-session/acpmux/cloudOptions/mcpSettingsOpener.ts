// What Cloud options > MCP servers' "Add in Settings" runs: the composer wires it to Settings > Integrations >
// Connections (where a server is connected); unset, the section shows no link.
import { useSyncExternalStore } from "react";

type Opener = (() => void) | undefined;
let opener: Opener;
const listeners = new Set<() => void>();

/** Sets (or, with `undefined`, clears) the opener; every shown section follows. */
export function setMcpSettingsOpener(open: Opener): void {
  opener = open;
  for (const listener of listeners) listener();
}

export function useMcpSettingsOpener(): Opener {
  return useSyncExternalStore(
    (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    () => opener,
  );
}
