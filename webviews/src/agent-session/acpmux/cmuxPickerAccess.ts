// The cmux tab remains discoverable when the account has not supplied a usable catalog.
// This is a rail action only. It never enters the harness catalog, search, defaults or fork targets.
import { useMemo, useState } from "react";
import { useReleaseFlag } from "../../experiments/releaseFlags";
import { callNative } from "./callNative";
import { useCloudSignedIn } from "./cloudMachines";
import {
  cloudInference,
  INCLUDED_MARK,
  INCLUDED_NAME,
  includedEntryId,
  includedOffers,
  isLocalCmuxId,
} from "./cloudV2Inference";
import { CONNECT_ACTIONS } from "./environments";
import { useT } from "./i18n";
import type { ModelPickerProps } from "./modelPickerLayout";
import type { QuickFamily } from "./quickModelMenuModel";

type Entries = ModelPickerProps["catalog"];

export function useCmuxPickerAccess(
  place: "local" | "cloud" | undefined,
  catalog: Entries,
  entries: Entries,
  refreshCatalog: ModelPickerProps["catalogRefresh"],
): QuickFamily | undefined {
  const enabled = useReleaseFlag("particleInferenceRelease");
  const signedIn = useCloudSignedIn();
  const t = useT();
  const [refresh, setRefresh] = useState<"idle" | "fetching" | "failed">("idle");
  const local = catalog.find((entry) => isLocalCmuxId(entry.id));
  const visible =
    enabled &&
    !!place &&
    !entries.some((entry) => entry.mark === INCLUDED_MARK || isLocalCmuxId(entry.id)) &&
    // A custom profile or a deliberately hidden launcher still belongs to the person who configured it.
    !(
      place === "local" &&
      local &&
      (!local.endpoint || local.requiresInferenceMode === false || local.pickable === false)
    );
  const id = place === "cloud" ? includedEntryId("Particle") : (local?.id ?? "cmux");
  const rescan = place === "local" && !local ? refreshCatalog : undefined;
  return useMemo(() => {
    if (!visible) return;
    const tab = {
      id,
      name: INCLUDED_NAME,
      mark: INCLUDED_MARK,
      accountName: t("cloudIncluded.settings.title"),
      models: [],
      more: [],
      unavailable: true,
    };
    if (signedIn === false) {
      return {
        ...tab,
        note: t("harnesses.signedOut"),
        logInLabel: t("auth.fix.signInCmux"),
        logIn: () => void callNative("action.run", { id: CONNECT_ACTIONS.cloudSignIn }).catch(() => undefined),
      };
    }
    return {
      ...tab,
      note: t(refresh === "failed" ? "picker.catalogRefreshError" : "picker.unavailable"),
      logInLabel: t(refresh === "fetching" ? "picker.catalogRefreshing" : "picker.refreshCatalog"),
      logInKeepsOpen: true as const,
      logIn: () => {
        if (refresh === "fetching") return;
        setRefresh("fetching");
        // Refreshing the daemon alone cannot restore missing billing and retention metadata.
        void cloudInference
          .refresh(true)
          .then(async (tiers) => {
            const offers = includedOffers(tiers);
            if (!offers.some((offer) => place === "cloud" || offer.inferenceMode)) {
              setRefresh("failed");
              return;
            }
            await rescan?.refresh();
            setRefresh("idle");
          })
          .catch(() => setRefresh("failed"));
      },
    };
  }, [visible, id, signedIn, t, refresh, place, rescan]);
}
