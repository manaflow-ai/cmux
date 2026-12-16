"use client";

import type { ReactNode } from "react";
import { useTranslations } from "next-intl";
import posthog from "posthog-js";
import { Link } from "../../../i18n/navigation";
import {
  downloadConfirmationHref,
  MAC_ARCH_LABELS,
  otherMacDownloadArches,
  type MacDownloadArch,
  type MacDownloadEdition,
} from "../../lib/download";
import { useDetectedMacArch } from "./use-detected-mac-arch";

const buildLinkClass =
  "text-foreground/85 underline underline-offset-2 decoration-link-underline transition-colors hover:text-foreground hover:decoration-foreground";

/**
 * Quiet inline architecture line under the primary Download CTA: names the
 * active macOS build (Apple Silicon by default, or Intel when detected) and
 * links directly to the other two builds (Intel / Universal / Apple Silicon)
 * through the same auto-downloading confirmation flow. `showActiveBuild={false}`
 * drops the active-build label, and `children` trails the links, so a page can
 * keep its whole download footnote on one short line.
 */
export function MacBuildLinks({
  edition = "classic",
  location = "hero",
  className,
  showActiveBuild = true,
  children,
}: {
  edition?: MacDownloadEdition;
  location?: string;
  className?: string;
  showActiveBuild?: boolean;
  children?: ReactNode;
}) {
  const t = useTranslations("common");
  const primaryArch = useDetectedMacArch();
  const others = otherMacDownloadArches(primaryArch);

  const captureArch = (arch: MacDownloadArch) => {
    posthog.capture("cmuxterm_download_clicked", {
      location,
      platform: "mac",
      arch,
      edition,
    });
  };

  return (
    <p className={`text-[13px] text-muted ${className ?? ""}`}>
      {showActiveBuild && (
        <>
          <span>{MAC_ARCH_LABELS[primaryArch]}</span>
          <span aria-hidden="true"> · </span>
        </>
      )}
      <span>{t("otherBuilds")} </span>
      {others.map((arch, index) => (
        <span key={arch}>
          {index > 0 && <span aria-hidden="true"> · </span>}
          <Link
            href={downloadConfirmationHref({ arch, edition })}
            onClick={() => captureArch(arch)}
            className={buildLinkClass}
          >
            {MAC_ARCH_LABELS[arch]}
          </Link>
        </span>
      ))}
      {children}
    </p>
  );
}
