// Which repository a bare id a reply names really is in: an Actions run (`run 47442234064`) or a
// commit (`3a7bd3e`). Leo 2026-12-05: "i feel like we're not heuristic-ing the github links and
// previews well enough sometimes?", and of leaving such an id unlinked: "nah i tnink we can find
// better solulus". The chip links the repository its words point at at once (proseIds.ts); this
// asks the host (`github.resolve`, acpmux's `ids.resolve`, which reads each candidate repository
// with the person's own GitHub login, all at once, and caches found and missing answers) and the
// chip moves its link in place when the answer names another repository. One ask per id and
// candidate list for the page's life (the oldest past MAX_KEPT go), at most MAX_RUNNING at a time.
import { useEffect, useSyncExternalStore } from "react";
import { callChipHost } from "./host";
import { useTranscriptReadOnly } from "../conversation/readOnly";

export type IdKind = "run" | "commit";
/** A repository that has the id: its page there, and what GitHub calls it. */
export type IdCandidate = { repo: string; url: string; title?: string; state?: string };
export type IdResolution = { candidates: IdCandidate[]; unknown: string[] };

/** Most repositories one id is looked for in (acpmux's `MAX_REPOS`). */
export const MAX_REPOS = 6;
const MAX_RUNNING = 4;
const MAX_KEPT = 1_000;

const known = new Map<string, IdResolution | "asking">();
const listeners = new Set<() => void>();
let queued: { key: string; kind: IdKind; id: string; repos: string[] }[] = [];
let running = 0;
let generation = 0;

const changed = () => {
  for (const listener of listeners) listener();
};

function parse(reply: unknown): IdResolution {
  const value = reply as { candidates?: unknown; unknown?: unknown } | undefined;
  const candidates = (Array.isArray(value?.candidates) ? value.candidates : []).flatMap((raw): IdCandidate[] => {
    const c = raw as Record<string, unknown>;
    if (typeof c?.repo !== "string" || typeof c.url !== "string" || !c.url.startsWith("https://github.com/")) return [];
    return [
      {
        repo: c.repo,
        url: c.url,
        title: typeof c.title === "string" ? c.title : undefined,
        state: typeof c.state === "string" ? c.state : undefined,
      },
    ];
  });
  const unknown = (Array.isArray(value?.unknown) ? value.unknown : []).filter((r): r is string => typeof r === "string");
  return { candidates, unknown };
}

function pump() {
  while (running < MAX_RUNNING && queued.length) {
    const next = queued.shift()!;
    const started = generation;
    running += 1;
    void callChipHost("github.resolve", { kind: next.kind, id: next.id, repos: next.repos })
      .then((reply) => {
        if (started !== generation) return;
        known.set(next.key, parse(reply));
        changed();
      })
      .finally(() => {
        if (started !== generation) return;
        running -= 1;
        pump();
      });
  }
}

function ask(key: string, kind: IdKind, id: string, repos: string[]) {
  if (known.has(key)) return;
  known.set(key, "asking");
  for (const [old, state] of known) {
    if (known.size <= MAX_KEPT) break;
    if (state !== "asking") known.delete(old);
  }
  queued.push({ key, kind, id, repos });
  pump();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => void listeners.delete(listener);
};

/** The host's answer for `id` in `repos` (likeliest first), once it has one; nothing is asked for
 *  fewer than two repositories (there is no other link to move to) or in a read-only transcript. */
export function useIdResolution(kind: IdKind, id: string, repos: readonly string[]): IdResolution | undefined {
  const readOnly = useTranscriptReadOnly();
  const asked = readOnly || repos.length < 2 ? [] : repos.slice(0, MAX_REPOS);
  const key = asked.length ? `${kind}:${id}:${asked.join(",").toLowerCase()}` : "";
  const read = () => {
    const state = key ? known.get(key) : undefined;
    return state === "asking" ? undefined : state;
  };
  const answer = useSyncExternalStore(subscribe, read, read);
  useEffect(() => {
    if (key) ask(key, kind, id, asked);
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `key` names kind, id and the repositories.
  }, [key]);
  return answer;
}

/** The repository named in a GitHub address (`https://github.com/o/r/...`). */
export const repositoryOf = (href: string) => /^https:\/\/github\.com\/([^/]+\/[^/]+)\//.exec(href)?.[1];

/** The candidates in the order asked, the heuristic's first, without repeats (case aside). */
export function candidateRepositories(first: string | undefined, rest: readonly (string | undefined)[]): string[] {
  const out: string[] = [];
  for (const repo of [first, ...rest]) {
    // GitHub's owner and name shapes (githubReferences.ts): no `.`, `..` or `-` first.
    if (!repo || !/^[A-Za-z0-9][\w.-]*\/[A-Za-z0-9_][\w.-]*$/.test(repo)) continue;
    if (out.length >= MAX_REPOS) break;
    if (!out.some((kept) => kept.toLowerCase() === repo.toLowerCase())) out.push(repo);
  }
  return out;
}

/** Where the chip links once the host answered: its own address while its repository has the id
 *  (or could not be read, or nobody has it), else the same address in the first repository that has it. */
export function resolvedHref(href: string, answer: IdResolution | undefined): string {
  const repo = repositoryOf(href);
  if (!answer || !repo || !answer.candidates.length) return href;
  // Its repository has it, or could not be read (a rate limit is no "not here").
  const here = (r: string) => r.toLowerCase() === repo.toLowerCase();
  if (answer.candidates.some((c) => here(c.repo)) || answer.unknown.some(here)) return href;
  const moved = answer.candidates[0]!;
  return href.replace(`https://github.com/${repo}/`, `https://github.com/${moved.repo}/`);
}

/** Tests start from no answers. */
export function resetIdResolutions() {
  generation += 1;
  known.clear();
  queued = [];
  running = 0;
  changed();
}
