"use client";

import { useSyncExternalStore } from "react";
import {
  setWebsiteAnalyticsEnabled,
  websiteAnalyticsState,
  type WebsiteAnalyticsState,
} from "../../../lib/posthog-client";

function subscribe(onChange: () => void) {
  window.addEventListener("storage", onChange);
  return () => window.removeEventListener("storage", onChange);
}

const serverState = (): WebsiteAnalyticsState | null => null;

/** The privacy policy's switch for website analytics in this browser. */
export function AnalyticsChoice() {
  const state = useSyncExternalStore(subscribe, websiteAnalyticsState, serverState);
  if (state === null) return null;

  if (state === "off-by-signal") {
    return (
      <p>
        <strong>Website analytics are off in this browser</strong> because it sends a Global
        Privacy Control or Do Not Track signal.
      </p>
    );
  }

  const enabled = state === "on";
  return (
    <p>
      <strong>
        {enabled ? "Website analytics are on in this browser." : "Website analytics are off in this browser."}
      </strong>{" "}
      <button
        type="button"
        className="underline underline-offset-2"
        onClick={() => {
          setWebsiteAnalyticsEnabled(!enabled);
          window.location.reload();
        }}
      >
        {enabled ? "Turn them off" : "Turn them back on"}
      </button>
    </p>
  );
}
