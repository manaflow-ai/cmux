import { NextDocView } from "../../docs/next/next-doc-view";
import { nextDocPage } from "@/data/next-docs/pages";
import { nextEditionHref } from "@/app/lib/next-edition";
import { buildAlternates, nextOpenGraphDefaults, nextTwitterSummary } from "@/i18n/seo";

const page = nextDocPage("getting-started")!;

export async function generateMetadata({ params }: { params: Promise<{ locale: string }> }) {
  const { locale } = await params;
  const title = `${page.title} — cmux docs`;
  const alternates = buildAlternates(locale, nextEditionHref("/docs"));
  return {
    // The layout's "%s — cmux docs" template only reaches child segments, not this index page.
    title,
    description: page.description,
    alternates,
    openGraph: {
      ...nextOpenGraphDefaults(title, "website"),
      title,
      description: page.description,
      url: alternates.canonical,
    },
    twitter: nextTwitterSummary(title, page.description, title),
  };
}

/** /next/docs: Getting started, in the cmux NEXT copy of the site. */
export default function NextEditionDocsIndex() {
  return <NextDocView page={page} edition />;
}
