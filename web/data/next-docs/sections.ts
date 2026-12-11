import { nextEditionHref } from "@/app/lib/next-edition";

// The sidebar of the cmux-next docs in the cmux NEXT copy of the site (/next/docs). Every page
// in `nextDocPages` is in exactly one section; tests/next-edition-docs.test.tsx checks that.

/** One sidebar section: a title and the slugs of its pages, in order. */
export interface NextDocSection {
  title: string;
  slugs: string[];
}

export const nextDocSections: NextDocSection[] = [
  { title: "Start", slugs: ["getting-started", "start", "updates"] },
  { title: "Layout", slugs: ["layout", "workspaces", "spaces", "command-palette"] },
  { title: "Terminals and browsers", slugs: ["browser", "markdown"] },
  { title: "Notifications", slugs: ["notifications"] },
  { title: "Programmability", slugs: ["cli", "mcp", "keyboard-shortcuts", "settings"] },
  { title: "Agents and Chief", slugs: ["home-and-chief", "agents", "own-keys", "agent-spend", "open-models"] },
  { title: "Machines", slugs: ["remote", "server", "cloud", "plans"] },
  { title: "How it works", slugs: ["architecture"] },
];

/** The path of a cmux-next page in the cmux NEXT copy of the site: /next/docs, /next/docs/<slug>. */
export function nextEditionDocHref(slug: string): string {
  return nextEditionHref(slug === "getting-started" ? "/docs" : `/docs/${slug}`);
}
