import { NextDocView } from "../../docs/next/next-doc-view";
import { nextDocPage } from "@/data/next-docs/pages";
import { nextEditionHref } from "@/app/lib/next-edition";
import { buildAlternates } from "@/i18n/seo";

const page = nextDocPage("getting-started")!;

export async function generateMetadata({ params }: { params: Promise<{ locale: string }> }) {
  const { locale } = await params;
  return {
    // The layout's "%s — cmux docs" template only reaches child segments, not this index page.
    title: `${page.title} — cmux docs`,
    description: page.description,
    alternates: buildAlternates(locale, nextEditionHref("/docs")),
  };
}

/** /next/docs: Getting started, in the cmux NEXT copy of the site. */
export default function NextEditionDocsIndex() {
  return <NextDocView page={page} edition />;
}
