"use client";

import { Menu } from "@base-ui-components/react/menu";
import { useTranslations } from "next-intl";
import posthog from "posthog-js";
import { useState } from "react";
import { Link, usePathname } from "../../../i18n/navigation";
import {
  BROWSER_NIGHTLY_PAGE,
  DOWNLOAD_CONFIRMATION_PATH,
  DOWNLOAD_PLATFORMS,
  downloadConfirmationHref,
  MAC_ARCH_LABELS,
  MAC_DOWNLOAD_ARCHES,
  macDownloadUrl,
  PLATFORM_DOWNLOADS,
  WAITLIST_PLATFORMS,
  type MacDownloadArch,
  type MacDownloadEdition,
  type WaitlistPlatform,
} from "../../lib/download";
import { ctaButtonStyle } from "./cta-styles";
import { PlatformIcon } from "./platform-icons";
import type { SiteEdition } from "./site-hrefs";
import { useDetectedMacArch } from "./use-detected-mac-arch";
import { WaitlistDialog } from "./waitlist-dialog";

// Per-size pill padding in px. downloadRight = gap LEFT of the divider,
// caretLeft = gap RIGHT of it. Applied as inline styles (not Tailwind classes)
// because the tuned values include odd px like 9/11 that have no spacing token,
// and because arbitrary values like `pr-[9px]` did not reliably resolve on the
// base-ui Menu.Trigger button; inline px renders the exact value in dev + prod.
const PILL_PADDING = {
  default: { downloadLeft: 20, downloadRight: 9, caretLeft: 7, caretRight: 11 },
  sm: { downloadLeft: 12, downloadRight: 7, caretLeft: 5, caretRight: 9 },
} as const;

export function DownloadButton({
  size = "default",
  location = "hero",
  className,
  edition,
}: {
  size?: "default" | "sm";
  location?: string;
  className?: string;
  /** On an edition landing page, link to that edition's GitHub release. */
  edition?: SiteEdition;
}) {
  const t = useTranslations("common");
  const tp = useTranslations("platforms");
  const tb = useTranslations("browserDownloads");
  const tf = useTranslations("footer");
  const tw = useTranslations("waitlist");
  const tn = useTranslations("next");
  const pathname = usePathname();
  const isSmall = size === "sm";
  const [waitlistPlatform, setWaitlistPlatform] =
    useState<WaitlistPlatform | null>(null);

  // Open the waitlist dialog on the next frame. Selecting a menu item fires
  // inside a pointer gesture; opening the dialog synchronously lets that same
  // gesture's trailing event count as an outside-press and dismiss the dialog
  // the instant it mounts. Deferring past the gesture lets it open and stay.
  const openWaitlist = (platform: WaitlistPlatform) => {
    requestAnimationFrame(() => setWaitlistPlatform(platform));
  };

  // On the confirmation page itself, navigating to the same route is a no-op
  // (the page stays mounted, so its auto-download won't re-fire). Point the CTA
  // straight at the asset there so it still works as a retry; everywhere else
  // it navigates same-tab to the confirmation page (no popup, no new tab, and
  // no detour to GitHub).
  const detectedArch = useDetectedMacArch();
  const resolvedEdition: MacDownloadEdition = edition ?? "classic";
  const onConfirmationPage = pathname === DOWNLOAD_CONFIRMATION_PATH;
  const macHrefFor = (arch: MacDownloadArch) =>
    onConfirmationPage
      ? macDownloadUrl(arch, resolvedEdition)
      : downloadConfirmationHref({ arch, edition: resolvedEdition });
  const macHref = macHrefFor(detectedArch);
  const plainMacLink = onConfirmationPage;

  // Resolve padding from the per-size config; applied inline so odd px render
  // exactly.
  const pad = PILL_PADDING[isSmall ? "sm" : "default"];
  const downloadStyle = {
    paddingLeft: pad.downloadLeft,
    paddingRight: pad.downloadRight,
  };
  const caretStyle = {
    paddingLeft: pad.caretLeft,
    paddingRight: pad.caretRight,
  };

  // The split button is one pill with two zones (Mac download + platform caret)
  // that tint independently on hover. `overflow-hidden` clips the hover tint to
  // the rounded corners; the divider and caret are kept barely-there so the
  // split affordance only surfaces when you reach for it.
  // In dark mode the pill is light and the divider/caret are dark, which reads
  // higher-contrast than the inverse in light mode, so dial those down further
  // under `dark:` to keep the split affordance equally quiet.
  // Slightly more breathing room after the label than the caret zone's
  // padding, so the divider sits a touch closer to the caret than to "Mac".
  // The hover tint is applied without a CSS transition on purpose: animating
  // background-color/opacity here promotes the sub-pixel-positioned zone into
  // its own WebKit compositing layer, which snaps to the device-pixel grid and
  // makes the label/caret visibly jump on hover (Safari only, worst at the
  // small size). Instant tint avoids the promotion, so nothing shifts.
  const downloadZone = `flex items-center hover:bg-background/[0.04] dark:hover:bg-background/[0.03] ${
    isSmall ? "gap-2 py-1.5 text-xs" : "gap-2.5 py-2.5 text-[15px]"
  }`;
  const caretZone =
    "group flex items-center justify-center hover:bg-background/[0.04] dark:hover:bg-background/[0.03] data-[popup-open]:bg-background/[0.04] dark:data-[popup-open]:bg-background/[0.03]";

  const captureMac = (arch: MacDownloadArch = detectedArch) =>
    posthog.capture("cmuxterm_download_clicked", {
      location,
      platform: "mac",
      arch,
      edition: resolvedEdition,
    });

  // The Apple mark artwork has an 814:1000 aspect ratio. Derive the box width
  // from its height so the glyph fills the frame instead of letterboxing inside
  // an over-wide box, and nudge it onto the label's cap-height midline.
  const logoHeight = isSmall ? 14 : 19;
  const logoWidth = (logoHeight * 814) / 1000;
  const logoNudge = isSmall ? -0.25 : -0.5;
  const macIcon = (
    <svg
      width={logoWidth}
      height={logoHeight}
      viewBox="0 0 814 1000"
      fill="currentColor"
      style={{ transform: `translateY(${logoNudge}px)` }}
      aria-hidden="true"
    >
      <path d="M788.1 340.9c-5.8 4.5-108.2 62.2-108.2 190.5 0 148.4 130.3 200.9 134.2 202.2-.6 3.2-20.7 71.9-68.7 141.9-42.8 61.6-87.5 123.1-155.5 123.1s-85.5-39.5-164-39.5c-76.5 0-103.7 40.8-165.9 40.8s-105.6-57.8-155.5-127.4c-58.3-81.6-105.6-208.4-105.6-328.6 0-193 125.6-295.5 249.2-295.5 65.7 0 120.5 43.1 161.7 43.1 39.2 0 100.4-45.8 175.1-45.8 28.3 0 130.3 2.6 197.2 99.2zM554.1 159.4c31.1-36.9 53.1-88.1 53.1-139.3 0-7.1-.6-14.3-1.9-20.1-50.6 1.9-110.8 33.7-147.1 75.8-28.9 32.4-57.2 83.6-57.2 135.4 0 7.8 1.3 15.6 1.9 18.1 3.2.6 8.4 1.3 13.6 1.3 45.4 0 102.5-30.4 137.6-71.2z" />
    </svg>
  );

  // A thin, evenly-weighted chevron (Lucide geometry) — the standard clean
  // dropdown caret. Stays faint, brightening only on hover/open.
  const caretIcon = (
    <svg
      width={isSmall ? 12 : 14}
      height={isSmall ? 12 : 14}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="2.25"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="opacity-40 group-hover:opacity-70 group-data-[popup-open]:opacity-70 dark:opacity-30 dark:group-hover:opacity-55 dark:group-data-[popup-open]:opacity-55"
      aria-hidden="true"
    >
      <path d="m6 9 6 6 6-6" />
    </svg>
  );

  return (
    <>
      <div
        // No CSS transition on the hover tint and no forced GPU layer (e.g.
        // `translateZ(0)`) on this pill: either one makes WebKit composite the
        // sub-pixel-positioned zones and snap them to the device-pixel grid on
        // hover, which reads as the label/caret jumping (Safari only, worst at
        // the small size). Keeping the hover repaint on the main thread matches
        // Chrome and stays stable; overflow-hidden still clips the tint since
        // the zones never get their own layer.
        className={`inline-flex items-stretch overflow-hidden whitespace-nowrap rounded-full bg-foreground font-medium ${
          className ?? ""
        }`}
        style={ctaButtonStyle}
      >
        {plainMacLink ? (
          <a
            href={macHref}
            download=""
            rel="noopener"
            onClick={() => captureMac(detectedArch)}
            className={downloadZone}
            style={downloadStyle}
            aria-label={t("downloadAccessibleName")}
          >
            {macIcon}
            {t("download")}
          </a>
        ) : (
          <Link
            href={macHref}
            onClick={() => captureMac(detectedArch)}
            className={downloadZone}
            style={downloadStyle}
            aria-label={t("downloadAccessibleName")}
          >
            {macIcon}
            {t("download")}
          </Link>
        )}

        <div className="my-2.5 w-px bg-background/[0.07] dark:bg-background/[0.05]" aria-hidden="true" />

        <Menu.Root>
          <Menu.Trigger
            className={caretZone}
            style={caretStyle}
            aria-label={t("otherPlatforms")}
          >
            {caretIcon}
          </Menu.Trigger>
          <Menu.Portal>
            <Menu.Positioner side="bottom" align="end" sideOffset={8} className="z-[1000]">
              <Menu.Popup className="z-[1000] min-w-52 origin-[var(--transform-origin)] rounded-lg border border-border bg-background p-1.5 text-foreground shadow-xl shadow-black/10 outline-none transition duration-150 ease-out data-[ending-style]:scale-[0.96] data-[ending-style]:opacity-0 data-[starting-style]:scale-[0.96] data-[starting-style]:opacity-0">
                {MAC_DOWNLOAD_ARCHES.map((arch) => {
                  const archHref = macHrefFor(arch);
                  return (
                    <Menu.Item
                      key={arch}
                      render={
                        plainMacLink ? (
                          // biome-ignore lint/a11y/useAnchorContent: Base UI injects the Menu.Item children into this anchor.
                          <a href={archHref} download="" rel="noopener" />
                        ) : (
                          <Link href={archHref} />
                        )
                      }
                      onClick={() => captureMac(arch)}
                      className={menuItemClass}
                    >
                      <PlatformIcon name="macos" />
                      <span className="flex-1 text-left">{tp("macos")}</span>
                      <span className="text-xs text-muted">
                        {MAC_ARCH_LABELS[arch]}
                      </span>
                    </Menu.Item>
                  );
                })}
                <Menu.Item
                  render={<Link href="/next" />}
                  onClick={() =>
                    posthog.capture("cmuxterm_download_clicked", {
                      location,
                      platform: "next",
                    })
                  }
                  className={menuItemClass}
                >
                  <NextIcon />
                  <span className="flex-1 text-left">{tn("title")}</span>
                </Menu.Item>
                {edition !== "next" && (
                  <>
                    <Menu.Item
                      render={<Link href="/ios" target="_blank" rel="noreferrer" />}
                      onClick={() =>
                        posthog.capture("cmuxterm_download_clicked", {
                          location,
                          platform: "ios",
                        })
                      }
                      className={menuItemClass}
                    >
                      <PlatformIcon name="ios" />
                      <span className="flex-1 text-left">{tp("ios")}</span>
                      <ExternalLinkIcon />
                    </Menu.Item>
                    <Menu.Item
                      render={<Link href={BROWSER_NIGHTLY_PAGE} />}
                      onClick={() =>
                        posthog.capture("cmux_browser_nightly_page_clicked", {
                          location,
                        })
                      }
                      className={menuItemClass}
                    >
                      <BrowserIcon />
                      <span className="flex-1 text-left">
                        {tb("eyebrow")} {tf("nightly")}
                      </span>
                    </Menu.Item>
                  </>
                )}
                {DOWNLOAD_PLATFORMS.map((platform) => (
                  <Menu.Item
                    key={platform}
                    render={<Link href={PLATFORM_DOWNLOADS[platform].page} />}
                    onClick={() =>
                      posthog.capture("cmux_browser_platform_page_clicked", {
                        location,
                        platform,
                      })
                    }
                    className={menuItemClass}
                  >
                    <PlatformIcon name={platform} />
                    <span className="flex-1 text-left">{tp(platform)}</span>
                  </Menu.Item>
                ))}
                <Menu.Separator className="mx-1 my-1.5 h-px bg-border" />
                <Menu.Group>
                  <Menu.GroupLabel className="px-2.5 pb-1 pt-1 text-xs text-muted">
                    {tw("join")}
                  </Menu.GroupLabel>
                  {WAITLIST_PLATFORMS.map((platform) => (
                    <Menu.Item
                      key={platform}
                      onClick={() => {
                        posthog.capture("cmuxterm_waitlist_opened", {
                          location,
                          platform,
                        });
                        openWaitlist(platform);
                      }}
                      className={menuItemClass}
                    >
                      <PlatformIcon name={platform} />
                      <span className="flex-1 text-left">{tp(platform)}</span>
                    </Menu.Item>
                  ))}
                </Menu.Group>
              </Menu.Popup>
            </Menu.Positioner>
          </Menu.Portal>
        </Menu.Root>
      </div>

      <WaitlistDialog
        target={waitlistPlatform}
        open={waitlistPlatform !== null}
        onOpenChange={(open) => {
          if (!open) setWaitlistPlatform(null);
        }}
        location={location}
      />
    </>
  );
}

const menuItemClass =
  "flex min-h-9 cursor-default select-none items-center gap-2.5 rounded-md px-2.5 py-2 text-sm text-foreground no-underline outline-none data-[highlighted]:bg-code-bg";

function ExternalLinkIcon() {
  return (
    <svg
      width="13"
      height="13"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="text-muted"
      aria-hidden="true"
    >
      <path d="M6 3.5H3.5v9h9V10" />
      <path d="M9.5 3.5h3v3" />
      <path d="m12.5 3.5-5 5" />
    </svg>
  );
}

/** cmux NEXT's own app icon, at the menu's 16 px glyph size. */
function NextIcon() {
  return (
    <img
      src="/next/icon-96.webp"
      alt=""
      width={16}
      height={16}
      className="rounded-[4px]"
      aria-hidden="true"
    />
  );
}

function BrowserIcon() {
  return (
    <svg
      width="16"
      height="16"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.8"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <rect x="3" y="4" width="18" height="16" rx="2" />
      <path d="M3 9h18" />
      <path d="M7 6.5h.01M10 6.5h.01" />
    </svg>
  );
}
