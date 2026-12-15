"use client";

import { useLocale, useTranslations } from "next-intl";
import { Link, usePathname } from "../../../i18n/navigation";
import { fallbackContentLocales } from "../../../i18n/locale-availability";
import { NavLinks } from "./nav-links";
import { DownloadButton } from "./download-button";
import { ThemeToggle } from "../theme";
import { GitHubStarsBadge } from "./github-stars";
import {
  useMobileDrawer,
  MobileDrawerOverlay,
  MobileDrawerToggle,
} from "./mobile-drawer";
import { BrandLogoLink } from "./brand-logo-link";
import { ContentLocaleLink } from "./content-locale-link";
import { siteHrefs, type SiteEdition } from "./site-hrefs";
import { ClassicBanner } from "./classic-banner";
import { nextEditionLaunched } from "@/app/lib/next-edition";
import { downloadConfirmationHref } from "@/app/lib/download";
import { ctaButtonStyle } from "./cta-styles";
import { useDetectedMacArch } from "./use-detected-mac-arch";

export function SiteHeader({
  section,
  hideLogo,
  wide,
  edition,
  editorial,
}: {
  section?: string;
  hideLogo?: boolean;
  /** Full-width header with a bottom border, for the three-column docs layout. */
  wide?: boolean;
  /**
   * Which copy of the site the page belongs to, so the logo and links stay in it: "next" for
   * cmux NEXT's own pages, "classic" for classic cmux's. Shared pages leave it out and the path
   * decides (a /classic URL is classic after launch).
   */
  edition?: SiteEdition;
  /** Clean Radius-inspired editorial bar with right-aligned links and single Download pill. */
  editorial?: boolean;
}) {
  const pathname = usePathname();
  const hrefs = siteHrefs(edition, pathname);
  const { home: homeHref, docs: docsHref } = hrefs;
  const isNext = hrefs.edition === "next";
  const downloadEdition = isNext || pathname === homeHref ? hrefs.edition : undefined;
  const detectedArch = useDetectedMacArch();
  const nextDownloadHref = downloadConfirmationHref({
    arch: detectedArch,
    edition: "next",
  });
  const t = useTranslations("nav");
  const tc = useTranslations("common");
  const locale = useLocale();
  const { open, toggle, close, drawerRef, buttonRef } = useMobileDrawer();

  return (
    <>
      {nextEditionLaunched && hrefs.edition === "classic" && <ClassicBanner />}
      <header
        className={`sticky top-0 z-30 w-full ${
          editorial
            ? "border-b border-black/[0.06] bg-background/85 backdrop-blur-md dark:border-white/[0.08]"
            : wide
              ? "border-b border-border/70 bg-background/90 backdrop-blur"
              : "bg-background"
        }`}
      >
        <div
          className={
            editorial
              ? "mx-auto flex h-14 w-full max-w-[1200px] items-center justify-between gap-4 px-6"
              : `w-full ${wide ? "" : "max-w-6xl"} mx-auto flex h-12 items-center px-6 min-[940px]:grid min-[940px]:grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)] min-[940px]:gap-4`
          }
        >
          {/* Left: logo + section */}
          <div className={`flex min-w-0 items-center ${editorial ? "gap-2.5" : "gap-3"}`}>
            {!hideLogo && (
              editorial ? (
                <BrandLogoLink href={homeHref} className="next-brand-link">
                  <img
                    src="/logo.png"
                    alt="cmux"
                    width={24}
                    height={24}
                    className="next-brand-icon"
                  />
                  <span className="next-brand-lockup">
                    <span className="next-brand-word">cmux</span>
                    {section && <span className="next-brand-edition">{section}</span>}
                  </span>
                </BrandLogoLink>
              ) : (
                <>
                  <BrandLogoLink
                    href={homeHref}
                    className={`flex items-center ${edition === "next" ? "gap-1.5" : "gap-2.5"}`}
                  >
                    <img
                      src="/logo.png"
                      alt="cmux"
                      width={24}
                      height={24}
                      className="rounded-md"
                    />
                    <span className="text-sm font-semibold tracking-tight">
                      cmux
                    </span>
                  </BrandLogoLink>
                  {section && (
                    <>
                      <span className="text-border text-[13px]">/</span>
                      <span className="text-[13px] text-muted">{section}</span>
                    </>
                  )}
                </>
              )
            )}
          </div>

          {editorial ? (
            <div className="flex min-w-0 items-center justify-end gap-5">
              <nav className="hidden items-center gap-5 text-[13.5px] text-muted min-[940px]:flex">
                <Link href={docsHref} className="hover:text-foreground transition-colors">
                  {t("docs")}
                </Link>
                <Link href={hrefs.changelog} className="hover:text-foreground transition-colors">
                  {t("changelog")}
                </Link>
                <Link href={hrefs.community} className="hover:text-foreground transition-colors">
                  {t("community")}
                </Link>
              </nav>
              <div className="flex items-center gap-3">
                <GitHubStarsBadge iconOnlyOnMobile />
                <ThemeToggle />
                <Link
                  href={nextDownloadHref}
                  className="hidden h-8 items-center whitespace-nowrap rounded-full bg-foreground px-4 text-[13px] font-medium transition-[opacity,transform] duration-150 hover:opacity-85 active:scale-[0.96] min-[940px]:inline-flex"
                  style={ctaButtonStyle}
                >
                  {tc("download")}
                </Link>
                <MobileDrawerToggle
                  open={open}
                  onClick={toggle}
                  buttonRef={buttonRef}
                />
              </div>
            </div>
          ) : (
            <>
              {/* Center: nav links */}
              <nav className="hidden min-w-0 items-center justify-center gap-4 text-sm text-muted min-[940px]:flex">
                <NavLinks hrefs={hrefs} />
              </nav>

              {/* Right: GitHub stars + Download + theme + mobile */}
              <div className="ml-auto flex min-w-0 items-center justify-end gap-3 min-[940px]:ml-0">
                <GitHubStarsBadge iconOnlyOnMobile />
                <div className="hidden min-[940px]:block">
                  <DownloadButton
                    size="sm"
                    location="navbar"
                    edition={downloadEdition}
                  />
                </div>
                <ThemeToggle />
                <MobileDrawerToggle
                  open={open}
                  onClick={toggle}
                  buttonRef={buttonRef}
                />
              </div>
            </>
          )}
        </div>
      </header>

      {/* Mobile overlay + drawer */}
      <MobileDrawerOverlay open={open} onClose={close} />
      <nav
        ref={drawerRef}
        role="navigation"
        aria-label="Main navigation"
        className={`fixed inset-y-0 right-0 z-50 w-56 bg-background border-l border-border overflow-y-auto transition-transform min-[940px]:hidden ${
          open ? "translate-x-0" : "translate-x-full invisible"
        }`}
      >
        <div className="flex items-center justify-end gap-1 px-4 h-12">
          <ThemeToggle />
          <button
            onClick={close}
            className="w-8 h-8 flex items-center justify-center text-muted hover:text-foreground transition-colors"
            aria-label={tc("closeMenu")}
          >
            <svg
              width="16"
              height="16"
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              strokeWidth="2"
              strokeLinecap="round"
              strokeLinejoin="round"
              aria-hidden="true"
            >
              <path d="M18 6L6 18M6 6l12 12" />
            </svg>
          </button>
        </div>

        <div className="flex flex-col gap-3 text-sm text-muted px-4 pb-4">
          <Link
            href={docsHref}
            onClick={close}
            className="hover:text-foreground transition-colors py-1"
          >
            {t("docs")}
          </Link>
          <Link
            href={hrefs.blog}
            onClick={close}
            className="hover:text-foreground transition-colors py-1"
          >
            {t("blog")}
          </Link>
          <Link
            href={hrefs.changelog}
            onClick={close}
            className="hover:text-foreground transition-colors py-1"
          >
            {t("changelog")}
          </Link>
          <Link
            href={hrefs.community}
            onClick={close}
            className="hover:text-foreground transition-colors py-1"
          >
            {t("community")}
          </Link>
          <ContentLocaleLink
            href={hrefs.pricing}
            currentLocale={locale}
            contentLocales={fallbackContentLocales}
            onClick={close}
            className="hover:text-foreground transition-colors py-1"
          >
            {t("pricing")}
          </ContentLocaleLink>
          <GitHubStarsBadge location="mobile_drawer" />
          <div className="pt-2">
            {isNext ? (
              <Link
                href={nextDownloadHref}
                onClick={close}
                className="inline-flex h-8 items-center whitespace-nowrap rounded-full bg-foreground px-4 text-[13px] font-medium transition-[opacity,transform] duration-150 hover:opacity-85 active:scale-[0.96]"
                style={ctaButtonStyle}
              >
                {tc("download")}
              </Link>
            ) : (
              <DownloadButton size="sm" location="mobile_drawer" edition={downloadEdition} />
            )}
          </div>
        </div>
      </nav>
    </>
  );
}
