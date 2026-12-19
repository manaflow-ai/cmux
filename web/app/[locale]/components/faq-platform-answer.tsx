"use client";

import { useTranslations } from "next-intl";
import posthog from "posthog-js";
import { useState } from "react";
import { LazyWaitlistDialog, preloadWaitlistDialog } from "./lazy-waitlist-dialog";

const LOCATION = "faq";

/**
 * Renders the "What platforms does it support?" FAQ answer with an inline
 * trigger that opens the generic waitlist dialog. Client component because the
 * dialog needs open state; the FAQ answer copy carries a `<waitlist>` chunk.
 */
export function FaqPlatformAnswer({ linkClass }: { linkClass: string }) {
  const t = useTranslations("home");
  const [open, setOpen] = useState(false);

  return (
    <>
      <p className="text-muted">
        {t.rich("faqPlatformA", {
          waitlist: (chunks) => (
            <button
              type="button"
              onPointerEnter={() => void preloadWaitlistDialog()}
              onFocus={() => void preloadWaitlistDialog()}
              onClick={() => {
                posthog.capture("cmuxterm_waitlist_opened", {
                  location: LOCATION,
                  platform: "any",
                });
                setOpen(true);
              }}
              className={linkClass}
            >
              {chunks}
            </button>
          ),
        })}
      </p>
      {open ? (
        <LazyWaitlistDialog
          target="any"
          open={open}
          onOpenChange={setOpen}
          location={LOCATION}
        />
      ) : null}
    </>
  );
}
