// What the host's answer about a path makes of its chip, for the chip itself (LinkChips.tsx) and for the rows
// the app's Metal transcript draws (metalRows/md/chips.ts).
import type { PathInfo, ReplyPolicy } from "./linkStore";
import { isDeniedPath } from "./paths";

/// The path gets no chip: it draws as it was written.
export const pathReadsAsText = (info: PathInfo | undefined, policy: ReplyPolicy): boolean =>
  info?.place === "denied" ||
  info?.place === "missing" ||
  (info?.place === "outside" && policy.outsideRoots === "text");

/// The host opens the path: it is in the session's folders, or outside them where that is let open.
export const pathOpens = (info: PathInfo | undefined, policy: ReplyPolicy): boolean =>
  info?.place === "root" || (info?.place === "outside" && policy.outsideRoots !== "text");

/// `path` is a file a bare name may stand for.
export const isNamedFile = (path: string, info: PathInfo | undefined, policy: ReplyPolicy): boolean =>
  !isDeniedPath(path) && !info?.folder && pathOpens(info, policy);
