// The one place the shared-data consent sheet is mounted (App.tsx): whatever asked for it (a start the backend
// refused with `cloud_inference_consent_needed`, the model picker's included row, a limit card's switch) opens it
// through the store (cloudV2Inference.ts `askConsent`), and the store hears the answer.
import { useMemo } from "react";
import { cloudInference, useInferenceConsentAsk, type CloudInferenceStore } from "./cloudV2Inference";
import { consentView } from "./inferenceConsent";
import { InferenceConsentDialog } from "./InferenceConsentDialog";

export function InferenceConsentHost({ store = cloudInference }: { store?: CloudInferenceStore }) {
  const asked = useInferenceConsentAsk(store);
  const port = useMemo(() => store.port(), [store]);
  if (!asked) return null;
  const view = consentView(asked.tiers);
  if (!view.show) return null;
  return (
    <InferenceConsentDialog
      view={view}
      port={port}
      onClose={() => store.closeConsent()}
      onAgreed={(tiers) => store.closeConsent({ tiers })}
    />
  );
}
