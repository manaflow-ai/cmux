"use client";

import { isNextEditionPath } from "@/app/lib/next-edition";
import { usePathname } from "../../../i18n/navigation";
import { DownloadButton } from "./download-button";
import { GitHubButton } from "./github-button";

export function BlogCTA() {
  const pathname = usePathname();
  const isNext = isNextEditionPath(pathname);
  const blogPath = pathname.replace(/^\/next(?=\/|$)/u, "");
  if (blogPath === "/blog") return null;

  const slug = blogPath.replace("/blog/", "");
  const location = `blog-${slug}`;

  return (
    <div className="flex flex-wrap items-center justify-center gap-3 mt-12">
      <DownloadButton location={location} edition={isNext ? "next" : undefined} />
      <GitHubButton location={location} />
    </div>
  );
}
