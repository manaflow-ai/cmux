// What every view of one Cloud environment shares: the small sheet (EnvironmentSheet.tsx) and Settings > Cloud's
// Project & Setup page (pages/settings/components/CloudEnvironmentsCard.tsx). Both draw the same fields
// (EnvironmentFields.tsx) over one EnvironmentStore, say the same sentence for each failure, and read again on
// their own after a failed read.
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import type { EnvironmentSection } from "./environmentModel";
import type { EnvironmentState, EnvironmentStore } from "./environmentStore";
import { L } from "./strings";

export const environmentErrorKeys: Record<NonNullable<EnvironmentState["error"]>, string> = {
  load: L.envLoadFailed,
  save: L.envSaveFailed,
  // Never shown as an alert: a read that found no Default is read again on its own (below).
  missing: L.envStillLoading,
  name: L.envNameRequired,
  names: L.envInvalidNames,
  script: L.envScriptTooLarge,
  file: L.envFileFailed,
  copy: L.envCopyFailed,
  secret: L.envSecretRequired,
  hosts: L.envInvalidHosts,
  hostless: L.envSecretNoHosts,
  header: L.envInvalidHeader,
  route: L.envReservedHeader,
  value: L.envInvalidValue,
  retype: L.envSecretRetype,
  dropped: L.envRouteDropped,
  vaultDown: L.envVaultDown,
  vaultHost: L.envVaultPublicSuffix,
  vaultText: L.envVaultNotPlainText,
  vaultUnreadable: L.envVaultUnreadable,
  vaultRefused: L.envVaultRefused,
  click: L.envSaveNeedsClick,
};

export const environmentSectionKeys: Record<EnvironmentSection, string> = {
  overview: L.envTitle,
  network: L.envNetwork,
  secrets: L.envSecrets,
  script: L.envScript,
  variables: L.envVariables,
};

/**
 * A failed read of the environment, or one that found no Default, is a read: the view asks again on its own,
 * says nothing while it recovers and one quiet line once that lasts, with no button (Leo, 2026-11-22: "vacuous
 * decisions like that should be just done"). A failed `create` is not a read (asking again makes an
 * environment): it keeps its message and Retry. The suggested setup script is a read too.
 */
export function useEnvironmentReads(store: EnvironmentStore, state: EnvironmentState) {
  const unread = state.open && !state.draft && (state.error === "load" || state.error === "missing");
  const readAgain = unread && !store.retryCreates;
  const loadRetry = useAutoRetry(readAgain, () => void store.retry(), { busy: state.loading });
  const deriveRetry = useAutoRetry(state.open && !!state.deriveFailed, () => void store.derive(), {
    busy: !!state.deriving,
  });
  return {
    unread,
    readAgain,
    readStillTrying: readAgain && loadRetry.stillTrying,
    deriveStillTrying: deriveRetry.stillTrying,
  };
}
