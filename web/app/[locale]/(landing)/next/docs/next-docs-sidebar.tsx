"use client";

import { usePathname } from "@/i18n/navigation";
import { Link } from "@/i18n/navigation";
import { nextEditionShortName } from "@/app/lib/next-edition";

/** The docs' name in the sidebar: cmux NEXT docs, or cmux 1.0 docs after launch. */
const docsLabel = `cmux ${nextEditionShortName()} docs`;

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

function SectionList({ sections, current }: { sections: NextDocsSidebarSection[]; current: string }) {
  return (
    <div className="space-y-6">
      {sections.map((section) => (
        <div key={section.title}>
          <p className="mb-1.5 text-xs font-medium text-muted">{section.title}</p>
          <ul className="space-y-0.5">
            {section.links.map((link) => {
              const active = link.href === current;
              return (
                <li key={link.href}>
                  <Link
                    href={link.href}
                    aria-current={active ? "page" : undefined}
                    className={`block rounded-md px-2 py-1 text-[14px] transition-colors ${
                      active
                        ? "bg-code-bg font-medium text-foreground"
                        : "text-muted hover:text-foreground"
                    }`}
                  >
                    {link.title}
                  </Link>
                </li>
              );
            })}
          </ul>
        </div>
      ))}
    </div>
  );
}

/**
 * The cmux NEXT docs sidebar: sticky beside the page on wide screens, a menu above the page on
 * phones. The current page is the one whose href matches the path (without its locale).
 */
export function NextDocsSidebar({ sections }: { sections: NextDocsSidebarSection[] }) {
  const pathname = usePathname().replace(/\/+$/, "");
  const currentTitle = sections.flatMap((s) => s.links).find((l) => l.href === pathname)?.title;
  return (
    <>
      <details className="group mb-6 rounded-lg border border-border lg:hidden">
        <summary className="flex cursor-pointer list-none items-center justify-between px-4 py-2.5 text-[14px]">
          <span className="truncate font-medium">{currentTitle ?? docsLabel}</span>
          <span aria-hidden className="text-muted transition-transform group-open:rotate-180">⌄</span>
        </summary>
        <nav aria-label={docsLabel} className="border-t border-border px-3 pb-4 pt-3">
          <SectionList sections={sections} current={pathname} />
        </nav>
      </details>
      <nav
        aria-label={docsLabel}
        className="sticky top-[61px] hidden max-h-[calc(100dvh-61px)] w-56 shrink-0 overflow-y-auto pb-10 pr-4 lg:block"
      >
        <SectionList sections={sections} current={pathname} />
      </nav>
    </>
  );
}
