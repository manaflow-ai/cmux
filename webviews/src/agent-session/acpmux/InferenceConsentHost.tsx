// The one place the shared-data consent is asked (App.tsx): whatever asked for it (a start the backend refused
// with `cloud_inference_consent_needed`, the model picker's included row, a limit card's switch) opens it through
// the store (cloudV2Inference.ts `askConsent`), and the store hears the answer.
//
// In the app it is the app's own dialog (`cloud.inference.consent`: the same card as every other agent-pane
// confirmation, centered in the pane). The page gives the words; the app answers which button the person clicked,
// and for Agree a ticket it minted on that click, good for exactly this option set. The page then sets the option
// with that ticket. Outside the app, on an app that does not know the request, and for a team member who can only
// read the ask (no Agree to press), the page draws its own sheet (InferenceConsentDialog.tsx).
import { useEffect, useMemo, useRef, useState } from "react";
import { cloudInference, useInferenceConsentAsk, type CloudInferenceStore, type ConsentAsk } from "./cloudV2Inference";
import { useT } from "./i18n";
import { CLOUD_INFERENCE_OPTION, consentView } from "./inferenceConsent";
import { InferenceConsentDialog } from "./InferenceConsentDialog";
import { hasNativeHost } from "./native";
import { askApp, nativeConsentAsk, type NativeConsent } from "./nativeConsent";

export function InferenceConsentHost({
  store = cloudInference,
  native,
}: {
  store?: CloudInferenceStore;
  /** The app's dialog; by default the app's when the page runs in it. `null`: always the page's sheet. */
  native?: NativeConsent | null;
}) {
  const asked = useInferenceConsentAsk(store);
  const port = useMemo(() => store.port(), [store]);
  const t = useT();
  // The ask the page draws itself: the app could not, or its agreement could not be recorded (`failed`).
  const [own, setOwn] = useState<{ ask: ConsentAsk; failed: boolean }>();
  const sent = useRef<ConsentAsk | undefined>(undefined);
  const app = native === undefined ? (hasNativeHost() ? askApp : null) : native;
  useEffect(() => {
    if (!asked || !app || sent.current === asked) return;
    const view = consentView(asked.tiers);
    if (!view.show || !view.canAgree) return;
    sent.current = asked;
    const ask = nativeConsentAsk(view, t);
    const current = () => store.consent() === asked;
    void app(ask).then(
      (reply) => {
        if (!current()) return;
        // Anything but an agreement with its ticket changes nothing ("Not now", Escape, the pane closed).
        const ticket = reply && reply.answer === "agree" && typeof reply.ticket === "string" ? reply.ticket : "";
        if (!ticket) return store.closeConsent();
        void port.set(CLOUD_INFERENCE_OPTION, ask.value, { ticket }).then(
          (meta) => {
            if (current()) store.closeConsent({ tiers: meta ? meta.inference : undefined });
          },
          () => {
            if (current()) setOwn({ ask: asked, failed: true });
          },
        );
      },
      () => {
        if (current()) setOwn({ ask: asked, failed: false });
      },
    );
  }, [asked, app, store, port, t]);
  if (!asked) return null;
  const view = consentView(asked.tiers);
  if (!view.show) return null;
  // The app's dialog is up (or about to be): the page draws nothing over it.
  if (app && view.canAgree && own?.ask !== asked) return null;
  return (
    <InferenceConsentDialog
      view={view}
      port={port}
      failed={own?.ask === asked && own.failed}
      onClose={() => store.closeConsent()}
      onAgreed={(tiers) => store.closeConsent({ tiers })}
    />
  );
}
