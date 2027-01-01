"use client";

import type { ComponentProps } from "react";
import { createNavigation } from "next-intl/navigation";
import { editionLinkHref } from "@/app/lib/next-edition";
import { routing } from "./routing";

const navigation = createNavigation(routing);

/**
 * next-intl's Link, keeping cmux NEXT's pages on cmux NEXT: on a page under /next, a link to a
 * shared page (/blog/<post>, /community, ...) goes to its /next copy (editionLinkHref).
 */
export function Link({ href, ...props }: ComponentProps<typeof navigation.Link>) {
  const pathname = navigation.usePathname();
  const target = typeof href === "string" ? editionLinkHref(pathname, href) : href;
  return <navigation.Link href={target} {...props} />;
}
