// What a Cloud limit card's own buttons do (CloudLimitActions.tsx draws them): the data-tier switches act here
// (the consent sheet, a revoke), Buy credits opens the checkout page the backend names, and the rest open a page of
// Settings.
import { callChipHost } from "./chips/host";
import type { CloudLimit } from "./cloudLimit";
import { cloudInference, type CloudInferenceStore } from "./cloudV2Inference";
import { settingsLink, openAppLink } from "./links";

/// Where each of the card's own buttons goes: a page of Settings, opened by the app from the person's click on a
/// link in this build's scheme (links.ts), as Set up Cloud does. Credits and the cap are on Settings > Accounts >
/// Billing (the packs for sale, the wallets, Manage Billing); the person's own model login and the data-tier switch
/// are on Settings > Cloud. No money moves from the chat: the checkout opens from the billing card.
export const CLOUD_LIMIT_SETTINGS = {
  "switch-zdr": "cloud",
  "switch-retained": "cloud",
  "buy-credits": "accounts",
  "manage-billing": "accounts",
  "team-plan": "accounts",
  "own-login": "cloud",
} as const;
export type CloudLimitAppAction = keyof typeof CLOUD_LIMIT_SETTINGS;
type AppAction = CloudLimitAppAction;

/// Runs one of the card's own buttons; rejects with words when nothing opened. `changed`: the button changed what
/// refused the start (the mode switched, a checkout opened), so the card leads with Retry.
export type CloudLimitHandlers = {
  run(action: AppAction, limit: CloudLimit): Promise<{ changed?: boolean } | unknown>;
};

const openSettings = (action: AppAction) => openAppLink(settingsLink(CLOUD_LIMIT_SETTINGS[action]));

/// The app's own buttons. `store`: included inference as the page knows it (cloudV2Inference.ts); `openURL`: the
/// host's way to open a web page (the sign-in pages' own).
export function cloudLimitAppHandlers(
  store: CloudInferenceStore = cloudInference,
  openURL: (url: string) => void = (url) => void callChipHost("browser.openIn", { url, browserId: "cmux" }),
  settings: (action: AppAction) => void = openSettings,
): CloudLimitHandlers {
  return {
    run: async (action, limit) => {
      if (action === "switch-retained") {
        // The sheet asks first; the mode is on only once the person agreed in it.
        const outcome = await new Promise<string>((resolve) => {
          void store
            .askConsent({ onAgreed: () => resolve("agreed"), onClosed: () => resolve("closed") })
            .then((said) => said !== "shown" && said !== "agreed" && resolve(said));
        });
        if (outcome === "agreed") return { changed: true };
        // Nothing the page could read to ask with: Settings > Cloud has the same switch.
        if (outcome !== "closed") settings(action);
        return {};
      }
      if (action === "switch-zdr") {
        await store.revoke();
        return { changed: true };
      }
      if (action === "buy-credits") {
        // The limit tells us which pack can lift it. A balance may omit its kind or name a different wallet.
        const kind =
          limit.kind === "inference_zdr" ? "inference" : limit.kind === "machine_minutes" ? limit.kind : undefined;
        const url = kind && limit.credits?.canBuy ? await store.checkout(kind).catch(() => undefined) : undefined;
        if (!url) {
          settings(action);
          return {};
        }
        openURL(url);
        return { changed: true };
      }
      settings(action);
      return {};
    },
  };
}
