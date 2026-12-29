// LAUNCH-NO-TCC-PROMPTS: which folders a warm (an agent started before any person asks) may use.
// An agent starts with its cwd in the folder and may read it at once, so a warm never targets the
// home folder, "/", or a folder in a location macOS guards with a privacy prompt. The daemon refuses
// the same folders after resolving symlinks; this check is by spelling, before the request goes out.

import { PROTECTED_IN_HOME, PROTECTED_ROOTS } from "./protectedFolders.generated";

/// The one protected-folder list (cmux-tui/crates/acpmux/data/protected-folders.json, generated copy).
const GUARDED_IN_HOME = PROTECTED_IN_HOME.map((entry) => entry.path.toLowerCase());
const GUARDED_ROOTS = PROTECTED_ROOTS.map((entry) => entry.path.toLowerCase());
const GUARDED_ROOT_FIRST_SEGS = new Set(
  GUARDED_ROOTS.map((root) => {
    const slash = root.indexOf("/", 1);
    return slash === -1 ? root.slice(1) : root.slice(1, slash);
  }),
);
const GUARDED_HOME_FIRST_SEGS = new Set(
  GUARDED_IN_HOME.map((relative) => {
    const slash = relative.indexOf("/");
    return slash === -1 ? relative : relative.slice(0, slash);
  }),
);

function hasDotDotSegment(path: string, end: number): boolean {
  let pos = path.indexOf("..");
  while (pos !== -1 && pos < end) {
    if ((pos === 0 || path.charCodeAt(pos - 1) === 47) && (pos + 2 === end || path.charCodeAt(pos + 2) === 47)) {
      return true;
    }
    pos = path.indexOf("..", pos + 2);
  }
  return false;
}

/// The home folder `path` is in (`/Users/<name>` or `/home/<name>`), if any.
export function homeOf(path: string): string | undefined {
  const len = path.length;
  if (len < 7 || path.charCodeAt(0) !== 47) return undefined;
  let prefixLen = 0;
  const c1 = path.charCodeAt(1) | 32;
  if (
    c1 === 117 &&
    len >= 8 &&
    (path.charCodeAt(2) | 32) === 115 &&
    (path.charCodeAt(3) | 32) === 101 &&
    (path.charCodeAt(4) | 32) === 114 &&
    (path.charCodeAt(5) | 32) === 115 &&
    path.charCodeAt(6) === 47
  ) {
    prefixLen = 7;
  } else if (
    c1 === 104 &&
    (path.charCodeAt(2) | 32) === 111 &&
    (path.charCodeAt(3) | 32) === 109 &&
    (path.charCodeAt(4) | 32) === 101 &&
    path.charCodeAt(5) === 47
  ) {
    prefixLen = 6;
  } else {
    return undefined;
  }
  if (path.charCodeAt(prefixLen) === 47) return undefined;
  const slash = path.indexOf("/", prefixLen);
  return slash === -1 ? path : path.slice(0, slash);
}

/// True when an agent may be started in `cwd` without a person asking.
export function isWarmableCwd(cwd: string): boolean {
  let end = cwd.length;
  while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0 || cwd.charCodeAt(0) !== 47 || hasDotDotSegment(cwd, end)) return false;
  const path = end === cwd.length ? cwd : cwd.slice(0, end);
  const folded = path.toLowerCase();
  const seg1End = folded.indexOf("/", 1);
  const seg1 = seg1End === -1 ? folded.slice(1) : folded.slice(1, seg1End);
  if (GUARDED_ROOT_FIRST_SEGS.has(seg1)) {
    for (let i = 0; i < GUARDED_ROOTS.length; i += 1) {
      const root = GUARDED_ROOTS[i]!;
      if (
        folded.length >= root.length &&
        (folded.length === root.length || folded.charCodeAt(root.length) === 47) &&
        folded.startsWith(root)
      ) {
        return false;
      }
    }
  }
  if (seg1 !== "users" && seg1 !== "home") return true;
  if (seg1End === -1) return true;
  const userStart = seg1End + 1;
  const homeEnd = folded.indexOf("/", userStart);
  if (homeEnd === userStart) return true;
  if (homeEnd === -1) return false;
  const relStart = homeEnd + 1;
  const relSeg1End = folded.indexOf("/", relStart);
  const relSeg1 = relSeg1End === -1 ? folded.slice(relStart) : folded.slice(relStart, relSeg1End);
  if (!GUARDED_HOME_FIRST_SEGS.has(relSeg1)) return true;
  const foldedLen = folded.length;
  for (let i = 0; i < GUARDED_IN_HOME.length; i += 1) {
    const relative = GUARDED_IN_HOME[i]!;
    const relEnd = relStart + relative.length;
    if (
      relEnd <= foldedLen &&
      (relEnd === foldedLen || folded.charCodeAt(relEnd) === 47) &&
      folded.startsWith(relative, relStart)
    ) {
      return false;
    }
  }
  return true;
}
