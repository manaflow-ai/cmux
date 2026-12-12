import { createNavigation } from "next-intl/navigation";
import { routing } from "./routing";

export const { redirect, usePathname, useRouter, getPathname } =
  createNavigation(routing);

// Link keeps cmux NEXT's /next pages linking to their /next copies (edition-link.tsx).
export { Link } from "./edition-link";
