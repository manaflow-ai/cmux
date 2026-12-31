"use client";

import { useTranslations } from "next-intl";
import posthog from "posthog-js";
import { useState } from "react";
import { LazyWaitlistDialog, preloadWaitlistDialog } from "./lazy-waitlist-dialog";

/** Opens the generic waitlist dialog from a subtle one-line release prompt. */
export function WaitlistCallout({
  location = "bottom",
  className,
}: {
  location?: string;
  className?: string;
}) {
  const t = useTranslations("waitlist");
  const [open, setOpen] = useState(false);

  return (
    <>
      <p className={`text-sm text-muted ${className ?? ""}`}>
        {t("calloutText")}{" "}
        <button
          type="button"
          onPointerEnter={() => void preloadWaitlistDialog()}
          onFocus={() => void preloadWaitlistDialog()}
          onClick={() => {
            posthog.capture("cmuxterm_waitlist_opened", {
              location,
              platform: "any",
            });
            setOpen(true);
          }}
          className="text-foreground underline underline-offset-2 decoration-link-underline transition-colors hover:decoration-foreground"
        >
          {t("join")}
        </button>
      </p>

      {open ? (
        <LazyWaitlistDialog
          target="any"
          open={open}
          onOpenChange={setOpen}
          location={location}
        />
      ) : null}
    </>
  );
}
