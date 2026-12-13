import { notFound } from "next/navigation";
import { NextDocView } from "../../../docs/next/next-doc-view";
import { nextDocPage, nextDocPages } from "@/data/next-docs/pages";
import { nextEditionDocHref } from "@/data/next-docs/sections";
import { buildAlternates, nextOpenGraphDefaults, nextTwitterSummary } from "@/i18n/seo";

type Params = Promise<{ locale: string; slug: string }>;

/**
 * The pages are English under every locale, so only the English copies are built ahead of time
 * (one page per other locale keeps the route known there); every other locale's pages render on
 * their first request. That keeps about 450 duplicate pages out of the build.
 */
export async function generateStaticParams({ params }: { params: { locale: string } }) {
  const slugs = nextDocPages.filter((page) => page.slug !== "getting-started").map((page) => ({ slug: page.slug }));
  return params.locale === "en" ? slugs : slugs.slice(0, 1);
}

export async function generateMetadata({ params }: { params: Params }) {
  const { locale, slug } = await params;
  const page = nextDocPage(slug);
  if (!page) notFound();
  const fullTitle = `${page.title} — cmux docs`;
  const alternates = buildAlternates(locale, nextEditionDocHref(slug));
  return {
    title: page.title,
    description: page.description,
    alternates,
    openGraph: {
      ...nextOpenGraphDefaults(fullTitle, "website"),
      title: fullTitle,
      description: page.description,
      url: alternates.canonical,
    },
    twitter: nextTwitterSummary(fullTitle, page.description, fullTitle),
  };
}

/** /next/docs/<slug>: one cmux-next page in the cmux NEXT copy of the site. */
export default async function NextEditionDocPage({ params }: { params: Params }) {
  const { slug } = await params;
  const page = nextDocPage(slug);
  if (!page || slug === "getting-started") notFound();
  return <NextDocView page={page} edition />;
}
