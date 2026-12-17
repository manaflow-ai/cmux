// The shared-data consent as the app's own dialog (`cloud.inference.consent`): what the page sends and what the
// app answers. InferenceConsentHost.tsx decides when to ask the app and when to draw the page's sheet.
import { callNative } from "./callNative";
import type { Translate } from "./i18n";
import type { ConsentView } from "./inferenceConsent";

/** What the app's dialog shows, in the person's language, and the agreement its Agree is for. */
export type NativeConsentAsk = {
  title: string;
  lines: string[];
  agree: string;
  decline: string;
  value: "agree" | "agree:team";
};
export type NativeConsentAnswer = { answer: "agree"; ticket: string } | { answer: "decline" };
/** Asks in the app's dialog. Rejects when the app cannot (an older app, a pane not on screen). */
export type NativeConsent = (ask: NativeConsentAsk) => Promise<NativeConsentAnswer>;

export const askApp: NativeConsent = (ask) =>
  callNative<NativeConsentAnswer>("cloud.inference.consent", {
    title: ask.title,
    lines: ask.lines,
    agree: ask.agree,
    decline: ask.decline,
    value: ask.value,
  });

/** The app dialog's words: the sheet's own (InferenceConsentDialog.tsx), so the two never say different things. */
export function nativeConsentAsk(view: Extract<ConsentView, { show: true }>, t: Translate): NativeConsentAsk {
  const lead = t(view.free ? "inferenceConsent.leadFree" : "inferenceConsent.lead", { provider: view.provider });
  const lines = [`${lead} ${t("inferenceConsent.revoke")}`];
  if (view.models.length > 0) lines.push(t("inferenceConsent.appliesTo", { models: view.models.join(", ") }));
  if (view.team === "admin_enables") lines.push(t("inferenceConsent.teamAdmin"));
  return {
    title: view.trialEnded
      ? t("inferenceConsent.trialEndedTitle")
      : view.free
        ? t("inferenceConsent.titleFree", { provider: view.provider })
        : view.multiplier !== null
          ? t("inferenceConsent.titleMore", { times: view.multiplier })
          : t("inferenceConsent.title", { provider: view.provider }),
    lines,
    agree: t("inferenceConsent.agree"),
    decline: t("inferenceConsent.notNow"),
    value: view.team === "admin_enables" ? "agree:team" : "agree",
  };
}
