import { NextIntlClientProvider } from "next-intl";
import { getMessages } from "next-intl/server";
import { pruneClientMessages } from "@/i18n/client-messages";
import { nextEditionLaunched, nextEditionShortName } from "@/app/lib/next-edition";
import { SiteHeader } from "@/app/[locale]/components/site-header";
import { nextDocPage } from "@/data/next-docs/pages";
import { nextDocSections, nextEditionDocHref } from "@/data/next-docs/sections";
import { NextDocsSidebar, type NextDocsSidebarSection } from "./next-docs-sidebar";

// The cmux NEXT copy of the site stays out of search until it ships (app/lib/next-edition.ts).
export const metadata = nextEditionLaunched ? {} : { robots: { index: false, follow: true } };

const sections: NextDocsSidebarSection[] = nextDocSections.map((section) => ({
  title: section.title,
  links: section.slugs.flatMap((slug) => {
    const page = nextDocPage(slug);
    return page ? [{ href: nextEditionDocHref(slug), title: page.title }] : [];
  }),
}));

/**
 * The cmux NEXT docs at /next/docs: the cmux-next pages from data/next-docs, with their own
 * sidebar. The pages are English only, so the body is marked `lang="en"` under every locale.
 */
export default async function NextDocsLayout({ children }: { children: React.ReactNode }) {
  // Docs headings read the `docs` namespace, which the shared client catalog omits (as in the
  // /docs layout).
  const messages = pruneClientMessages(await getMessages());
  return (
    <NextIntlClientProvider messages={messages}>
      <div className="min-h-screen">
        <SiteHeader section={`${nextEditionShortName()} docs`} edition="next" wide />
        <div className="mx-auto flex w-full max-w-6xl flex-col px-6 pb-16 pt-6 lg:flex-row lg:gap-10 lg:pt-10">
          <NextDocsSidebar sections={sections} />
          <main className="min-w-0 flex-1">
            <div className="docs-content max-w-3xl text-[15px]" lang="en" dir="ltr">
              {children}
            </div>
          </main>
        </div>
      </div>
    </NextIntlClientProvider>
  );
}
