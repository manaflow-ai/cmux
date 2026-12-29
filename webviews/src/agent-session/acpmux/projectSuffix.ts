/// What tells projects with the same name apart in the folder popover (hq#1957 composer location
/// strip): Leo's list showed several rows named "cmux", one per worktree, each with its full path.
/// A name no other project shares gets no suffix. Projects sharing a name (case aside) each take the
/// fewest trailing folders of their path that no other project of that name has at the same depth:
/// a worktree's lane ("cg-lane-adopt"), or lane and folder ("cg-lane-adopt/composer") when the
/// folder is named for its branch while the label is the repo's. The project's own folder is left
/// out when it is the name. The home folder reads `~`. A path whose folders all match the end of
/// another's falls back to its parent folder, written from the root (or `~`).

type Named = { readonly cwd: string; readonly label: string };

type GroupMember = {
  readonly project: Named;
  readonly path: string;
  readonly homeParts: readonly string[];
  readonly ownLen: number;
};

/// Each ambiguous project's suffix, keyed by its `cwd` as given. Unique names are absent.
///
/// One pass per depth over a name's projects, counting the paths each tail is the end of: a tail
/// only its own path has tells it apart. Comparing each project with every other one of its name
/// was the square of that count: Leo's chats at 10K sessions named 4,000 folders, most of them
/// worktrees named "cmux", and the New Tab pages' folder menus and the composer's folder list ran
/// it on each change of any chat until a key waited seconds (Leo 2026-11-18, "typing in the
/// composer still slow 😞 there must be a lot of open stuff?"; bench/session-scale-typing.bench.ts).
export function projectSuffixes(projects: readonly Named[]): Map<string, string> {
  const groups = new Map<string, Named[]>();
  for (let i = 0; i < projects.length; i += 1) {
    const project = projects[i]!;
    const key = project.label.toLowerCase();
    const group = groups.get(key);
    if (group) group.push(project);
    else groups.set(key, [project]);
  }
  const suffixes = new Map<string, string>();
  for (const [labelLower, group] of groups) {
    if (group.length < 2) continue;
    const members: GroupMember[] = [];
    let firstPath: string | undefined;
    let distinctPaths = false;
    let deepest = 0;
    for (let i = 0; i < group.length; i += 1) {
      const project = group[i]!;
      const path = normalize(project.cwd);
      if (firstPath === undefined) firstPath = path;
      else if (path !== firstPath) distinctPaths = true;
      const homeParts = homeFoldedFromNormalized(path);
      const last = homeParts.length > 0 ? homeParts[homeParts.length - 1] : undefined;
      const ownLen = last !== undefined && last.toLowerCase() === labelLower ? homeParts.length - 1 : homeParts.length;
      if (ownLen > deepest) deepest = ownLen;
      members.push({ project, path, homeParts, ownLen });
    }
    if (!distinctPaths) continue;
    const count = members.length;
    const found: (string | undefined)[] = [];
    let foundCount = 0;
    const tails: string[] = [];
    for (let depth = 1; depth <= deepest && foundCount < count; depth += 1) {
      // A tail and the paths whose folders end in it at this depth: a shorter path's tail is all of
      // its folders, as `slice(-depth)` gives.
      const paths = new Map<string, string | null>();
      for (let i = 0; i < count; i += 1) {
        const member = members[i]!;
        const tail = tailKey(member.homeParts, member.ownLen, depth);
        tails[i] = tail;
        const seen = paths.get(tail);
        if (seen === undefined) paths.set(tail, member.path);
        else if (seen !== null && seen !== member.path) paths.set(tail, null);
      }
      for (let i = 0; i < count; i += 1) {
        if (found[i] !== undefined || depth > members[i]!.ownLen) continue;
        const tail = tails[i]!;
        if (paths.get(tail) !== null) {
          found[i] = tail;
          foundCount += 1;
        }
      }
    }
    for (let i = 0; i < count; i += 1) {
      const member = members[i]!;
      suffixes.set(member.project.cwd, found[i] ?? parentFolderFromParts(member.homeParts));
    }
  }
  return suffixes;
}

function normalize(cwd: string): string {
  let end = cwd.length;
  while (end > 1 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  return end === cwd.length ? cwd : cwd.slice(0, end);
}

/// The home folder as one `~` folder: /Users/me or /home/me.
function homeFoldedFromNormalized(path: string): string[] {
  const parts: string[] = [];
  const len = path.length;
  let i = 0;
  while (i < len) {
    while (i < len && path.charCodeAt(i) === 47) i += 1;
    if (i >= len) break;
    const start = i;
    while (i < len && path.charCodeAt(i) !== 47) i += 1;
    parts.push(path.slice(start, i));
  }
  if ((parts[0] === "Users" || parts[0] === "home") && parts.length >= 2) {
    const folded: string[] = ["~"];
    for (let j = 2; j < parts.length; j += 1) folded.push(parts[j]!);
    return folded;
  }
  return parts;
}

function tailKey(parts: readonly string[], ownLen: number, depth: number): string {
  if (ownLen === 0) return "";
  const start = ownLen > depth ? ownLen - depth : 0;
  let result = parts[start]!;
  for (let i = start + 1; i < ownLen; i += 1) result += "/" + parts[i]!;
  return result;
}

function parentFolderFromParts(parts: readonly string[]): string {
  const parentLen = parts.length > 0 ? parts.length - 1 : 0;
  if (parentLen === 0) return "/";
  let result = parts[0]!;
  for (let i = 1; i < parentLen; i += 1) result += "/" + parts[i]!;
  return parts[0] === "~" ? result : "/" + result;
}
