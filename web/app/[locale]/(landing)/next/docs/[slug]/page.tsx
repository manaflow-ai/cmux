import { notFound } from "next/navigation";
import { NextDocView } from "../../../docs/next/next-doc-view";
import { nextDocPage, nextDocPages } from "@/data/next-docs/pages";
import { nextEditionDocHref } from "@/data/next-docs/sections";
import { buildAlternates } from "@/i18n/seo";

type Params = Promise<{ locale: string; slug: string }>;

export function generateStaticParams() {
  return nextDocPages.filter((page) => page.slug !== "getting-started").map((page) => ({ slug: page.slug }));
}

export async function generateMetadata({ params }: { params: Params }) {
  const { locale, slug } = await params;
  const page = nextDocPage(slug);
  if (!page) notFound();
  return {
    title: page.title,
    description: page.description,
    alternates: buildAlternates(locale, nextEditionDocHref(slug)),
  };
}

/** /next/docs/<slug>: one cmux-next page in the cmux NEXT copy of the site. */
export default async function NextEditionDocPage({ params }: { params: Params }) {
  const { slug } = await params;
  const page = nextDocPage(slug);
  if (!page || slug === "getting-started") notFound();
  return <NextDocView page={page} edition />;
}
