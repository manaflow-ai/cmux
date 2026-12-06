import { NextDocView } from "../../docs/next/next-doc-view";
import { nextDocPage } from "@/data/next-docs/pages";

const page = nextDocPage("getting-started")!;

export const metadata = {
  title: page.title,
  description: page.description,
};

/** /next/docs: Getting started, in the cmux NEXT copy of the site. */
export default function NextEditionDocsIndex() {
  return <NextDocView page={page} edition />;
}
