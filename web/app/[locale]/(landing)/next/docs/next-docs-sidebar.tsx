"use client";

import { useEffect, useSyncExternalStore } from "react";
import { useTranslations } from "next-intl";
import { Link, usePathname } from "@/i18n/navigation";
import { DocsToc, useDocsHeadings } from "@/app/[locale]/components/docs-toc";
import { useMobileDrawer } from "@/app/[locale]/components/mobile-drawer";

/** One sidebar link, already resolved to its /next/docs href. */
export interface NextDocsSidebarLink {
  href: string;
  title: string;
}

/** One titled group of sidebar links. */
export interface NextDocsSidebarSection {
  title: string;
  links: NextDocsSidebarLink[];
}

/** Header height (h-12) plus its 1px bottom border, as in the classic docs (docs-nav.tsx). */
const HEADER_OFFSET = "top-[49px]";

/** Tailwind's `lg`: from here the sidebar is pinned beside the page instead of a drawer. */
const DESKTOP_QUERY = "(min-width: 1024px)";

function subscribeDesktop(onChange: () => void) {
  const mq = window.matchMedia(DESKTOP_QUERY);
  mq.addEventListener("change", onChange);
  return () => mq.removeEventListener("change", onChange);
}

/** Whether the window is at the pinned-sidebar width; null on the server. */
function useIsDesktop(): boolean | null {
  return useSyncExternalStore(
    subscribeDesktop,
    () => window.matchMedia(DESKTOP_QUERY).matches,
    () => null,
  );
}

function SectionList({
  sections,
  current,
  onNavigate,
}: {
  sections: NextDocsSidebarSection[];
  current: string;
  onNavigate: () => void;
}) {
  return (
    <nav>
      {sections.map((section) => (
        <div key={section.title} className="pt-8 first:pt-0">
          <div className="pb-2.5 pl-4 text-[12px] font-semibold leading-4 text-foreground">
            {section.title}
          </div>
          {section.links.map((link) => {
            const active = link.href === current;
            return (
              <Link
                key={link.href}
                href={link.href}
                onClick={onNavigate}
                aria-current={active ? "page" : undefined}
                className={`mb-px block rounded-xl py-1.5 pl-4 pr-3 text-[14px] leading-5 transition-colors ${
                  active
                    ? "bg-foreground/[0.06] font-medium text-foreground dark:bg-foreground/[0.09]"
                    : "text-foreground/70 hover:bg-foreground/[0.03] hover:text-foreground"
                }`}
              >
                {link.title}
              </Link>
            );
          })}
        </div>
      ))}
    </nav>
  );
}

/**
 * The cmux NEXT docs shell, laid out exactly like the classic docs (docs-nav.tsx): a sidebar fixed
 * to the left edge (a drawer on phones), the page with its section eyebrow, an "On this page"
 * column on the right, and the site footer. The current page is the one whose href matches the
 * path (without its locale).
 */
export function NextDocsNav({
  sections,
  children,
  footer,
}: {
  sections: NextDocsSidebarSection[];
  children: React.ReactNode;
  footer?: React.ReactNode;
}) {
  const { open, setOpen, toggle, close, drawerRef, buttonRef } = useMobileDrawer();
  const desktop = useIsDesktop();
  // Growing past the drawer width closes it, so its focus trap and scroll lock let go.
  useEffect(() => subscribeDesktop(() => {
    if (window.matchMedia(DESKTOP_QUERY).matches) setOpen(false);
  }), [setOpen]);
  // The drawer locks the page behind it at every drawer width (the shared hook stops at 940px).
  useEffect(() => {
    if (!open || desktop !== false) return;
    document.body.style.overflow = "hidden";
    return () => {
      document.body.style.overflow = "";
    };
  }, [open, desktop]);
  const { contentRef, headings, activeId, setActiveId } = useDocsHeadings();
  const tu = useTranslations("docs.ui");
  const pathname = usePathname().replace(/\/+$/, "");
  const section = sections.find((s) => s.links.some((l) => l.href === pathname));
  const page = section?.links.find((l) => l.href === pathname);

  return (
    <>
      {/* Mobile bar: menu and breadcrumb */}
      <div
        className={`sticky ${HEADER_OFFSET} z-20 flex h-11 items-center gap-3 border-b border-border/70 bg-background/90 px-4 backdrop-blur lg:hidden`}
      >
        <button
          ref={buttonRef}
          onClick={toggle}
          aria-expanded={open}
          aria-controls="next-docs-sidebar"
          aria-label={open ? tu("closeNavigation") : tu("openNavigation")}
          className="flex h-8 w-8 items-center justify-center rounded-lg text-muted transition-colors hover:bg-code-bg hover:text-foreground"
        >
          <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
            <path d="M3 6h18M3 12h18M3 18h18" />
          </svg>
        </button>
        <div className="flex min-w-0 flex-1 items-center gap-1.5 text-[13px]">
          {section && (
            <>
              <span className="truncate text-muted">{section.title}</span>
              <span className="text-muted" aria-hidden>›</span>
            </>
          )}
          {page && <span className="truncate font-medium text-foreground">{page.title}</span>}
        </div>
      </div>

      {/* The overlay covers the page for the drawer's whole width range (below lg), so a click
          outside always closes it. */}
      {open && (
        <div className="fixed inset-0 z-40 bg-black/50 lg:hidden" aria-hidden="true" onClick={close} />
      )}

      <aside
        ref={drawerRef}
        id="next-docs-sidebar"
        role="navigation"
        aria-label={tu("navigation")}
        // A closed drawer is off screen: keep its links out of the Tab order.
        inert={desktop === false && !open}
        className={`fixed bottom-0 left-0 top-0 z-50 w-[16.5rem] overflow-y-auto overscroll-contain border-r border-border bg-background px-5 pb-8 pt-5 transition-transform lg:top-[49px] lg:z-20 lg:translate-x-0 lg:border-r-0 ${
          open ? "translate-x-0" : "-translate-x-full"
        }`}
      >
        <SectionList sections={sections} current={pathname} onNavigate={close} />
      </aside>

      <div className="flex w-full lg:pl-[16.5rem]">
        <main className="min-w-0 flex-1">
          <div className="mx-auto w-full max-w-5xl px-6 pb-16 pt-8 lg:max-w-4xl lg:px-8 lg:pt-10">
            <div className="mb-2.5 h-5 min-w-0 truncate text-[14px] font-medium leading-5 text-muted">
              {section?.title}
            </div>
            <div ref={contentRef} className="docs-content text-[15px]" lang="en" dir="ltr">
              {children}
            </div>
          </div>
          {footer && <div className="border-t border-border/70">{footer}</div>}
        </main>

        <aside className="hidden w-[15.5rem] shrink-0 pr-6 xl:block">
          <div className="sticky top-[49px] max-h-[calc(100dvh-49px)] overflow-y-auto pb-10 pl-2 pt-10">
            <DocsToc headings={headings} activeId={activeId} onSelect={setActiveId} />
          </div>
        </aside>
      </div>
    </>
  );
}
