import { rememberRepository, resetGithubRefs, scanReferences } from "./githubRefsStore";

/** GitHub issue and pull request references written in prose. */
export type GithubReference = {
  start: number;
  end: number;
  text: string;
  href: string;
  /** A bare `#N`, which named no repository: its number (`href` is `repository`'s). */
  bare?: number;
};

// ASCII character-class bitmasks for zero-regex O(N) scanning.
const G_WORD = 1; // [A-Za-z0-9_]
const G_ALPHA = 2; // [A-Za-z]
const G_DIGIT = 4; // [0-9]
const G_ALNUM = 6; // [A-Za-z0-9]
const G_REPO_CHAR = 8; // [A-Za-z0-9_.-]
const G_REF_LEFT = 16; // [\w./&-]
const G_COMMIT_LEFT = 32; // [\w./#&:@-]
const G_HEX_LOWER = 64; // [0-9a-f]
const G_SHAPED = 128; // [-_.0-9]

const GC = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1)
  GC[c] |= G_WORD | G_DIGIT | G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT | G_HEX_LOWER | G_SHAPED;
for (let c = 65; c <= 90; c += 1) GC[c] |= G_WORD | G_ALPHA | G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT;
for (let c = 97; c <= 122; c += 1) GC[c] |= G_WORD | G_ALPHA | G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT;
for (let c = 97; c <= 102; c += 1) GC[c] |= G_HEX_LOWER;
GC[95] |= G_WORD | G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT | G_SHAPED; // _
GC[46] |= G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT | G_SHAPED; // .
GC[45] |= G_REPO_CHAR | G_REF_LEFT | G_COMMIT_LEFT | G_SHAPED; // -
GC[47] |= G_REF_LEFT | G_COMMIT_LEFT; // /
GC[38] |= G_REF_LEFT | G_COMMIT_LEFT; // &
GC[35] |= G_COMMIT_LEFT; // #
GC[58] |= G_COMMIT_LEFT; // :
GC[64] |= G_COMMIT_LEFT; // @

const UNICODE_WS_RE = /\s/;

function isWsChar(text: string, i: number): boolean {
  const c = text.charCodeAt(i);
  if (c <= 32) return c === 32 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  if (c === 0x00a0 || c === 0xfeff || (c >= 0x2000 && c <= 0x200a)) return true;
  return UNICODE_WS_RE.test(text[i]!);
}

function isValidRepositoryFormat(repo: string): boolean {
  const slash = repo.indexOf("/");
  if (slash <= 0 || slash >= repo.length - 1 || repo.indexOf("/", slash + 1) >= 0) return false;
  const c0 = repo.charCodeAt(0);
  const c1 = repo.charCodeAt(slash + 1);
  if (c0 >= 128 || (GC[c0]! & G_ALNUM) === 0 || c1 >= 128 || (GC[c1]! & G_ALNUM) === 0) return false;
  for (let i = 1; i < slash; i += 1) {
    const c = repo.charCodeAt(i);
    if (c >= 128 || (GC[c]! & G_REPO_CHAR) === 0) return false;
  }
  for (let i = slash + 2; i < repo.length; i += 1) {
    const c = repo.charCodeAt(i);
    if (c >= 128 || (GC[c]! & G_REPO_CHAR) === 0) return false;
  }
  return true;
}

/// The GitHub repositories of this machine's folders (`project.list`'s and each chat folder's
/// `origin`): the person's own checkouts, never a list shipped in the app. Agent replies read their
/// short names from the store (githubRefsStore.ts).
const machineRepositories = new Set<string>();

/// Adds this machine's repositories (`owner/repo`) to the store's known ones.
export function rememberRepositories(repositories: Iterable<string | undefined>): void {
  for (const repository of repositories) {
    if (!repository || !isValidRepositoryFormat(repository)) continue;
    if (machineRepositories.has(repository)) continue;
    machineRepositories.add(repository);
    mentionedRepoCurr.clear();
    mentionedRepoPrev.clear();
    rememberRepository(repository);
  }
}

/** Forgets the machine's repositories (tests). */
export function forgetRepositories(): void {
  machineRepositories.clear();
  mentionedRepoCurr.clear();
  mentionedRepoPrev.clear();
  resetGithubRefs();
}

/// Walks backward from `end` (exclusive) for `owner/repo` (`[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*`)
/// with start >= `minStart` and `(?<![leftMask])` before start. Returns repo start index or -1.
function scanOwnerRepoBackward(text: string, end: number, minStart: number, leftMask: number): number {
  let i = end;
  while (i > minStart) {
    const c = text.charCodeAt(i - 1);
    if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) i -= 1;
    else break;
  }
  const repoStart = i;
  if (repoStart >= end) return -1;
  const rc0 = text.charCodeAt(repoStart);
  if (rc0 >= 128 || (GC[rc0]! & G_ALNUM) === 0) return -1;
  if (repoStart <= minStart || text.charCodeAt(repoStart - 1) !== 47) return -1;
  const slash = repoStart - 1;
  let j = slash;
  while (j > minStart) {
    const c = text.charCodeAt(j - 1);
    if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) j -= 1;
    else break;
  }
  const ownerStart = j;
  if (ownerStart >= slash) return -1;
  const oc0 = text.charCodeAt(ownerStart);
  if (oc0 >= 128 || (GC[oc0]! & G_ALNUM) === 0) return -1;
  if (ownerStart > 0) {
    const prev = text.charCodeAt(ownerStart - 1);
    if (prev < 128 && (GC[prev]! & leftMask) !== 0) return -1;
  }
  return ownerStart;
}

/**
 * Finds explicit `owner/repo#123` and, when known, bare `#123` references. `kind` picks the
 * address: `issues` (the markdown editor) or `pull` (agent replies, whose chips open the pull
 * request card); GitHub redirects either to the other when the number is the other kind.
 * `aliases`: agent replies, read by the store (knownReferences). Without it, a `name #123` whose
 * name is repository-shaped is text, and a prose word ("PR #12") leaves a bare `#12`.
 */
export function githubReferences(
  text: string,
  repository?: string,
  kind: "issues" | "pull" = "issues",
  aliases = false,
): GithubReference[] {
  const len = text.length;
  let hash = text.indexOf("#");
  if (hash < 0) return [];
  if (aliases) return knownReferences(text, repository, kind);

  const out: GithubReference[] = [];
  let minStart = 0;

  while (hash >= 0) {
    // Verify `#` is followed by `[1-9][0-9]{0,9}(?![\w])`.
    if (hash + 1 >= len) break;
    const d0 = text.charCodeAt(hash + 1);
    if (d0 < 49 || d0 > 57) {
      hash = text.indexOf("#", hash + 1);
      continue;
    }
    let numEnd = hash + 2;
    const numCap = Math.min(len, hash + 11);
    while (numEnd < numCap) {
      const c = text.charCodeAt(numEnd);
      if (c >= 48 && c <= 57) numEnd += 1;
      else break;
    }
    if (numEnd < len) {
      const after = text.charCodeAt(numEnd);
      if (after < 128 && (GC[after]! & G_WORD) !== 0) {
        hash = text.indexOf("#", numEnd);
        continue;
      }
    }

    const prevCode = hash > 0 ? text.charCodeAt(hash - 1) : -1;

    // Branch 1: `owner/repo#N` (immediately preceded by `[A-Za-z0-9_.-]`).
    if (prevCode >= 0 && prevCode < 128 && (GC[prevCode]! & G_REPO_CHAR) !== 0) {
      const start = scanOwnerRepoBackward(text, hash, minStart, G_REF_LEFT);
      if (start >= 0) {
        const repo = text.slice(start, hash);
        const numStr = text.slice(hash + 1, numEnd);
        out.push({
          start,
          end: numEnd,
          text: text.slice(start, numEnd),
          href: `https://github.com/${repo}/${kind}/${numStr}`,
        });
        minStart = numEnd;
        hash = text.indexOf("#", numEnd);
      } else {
        hash = text.indexOf("#", hash + 1);
      }
      continue;
    }

    // Branch 2: `spaced #N` (immediately preceded by ASCII space ` `, charCode 32).
    if (prevCode === 32 && hash - 1 > minStart) {
      const last = text.charCodeAt(hash - 2);
      if (last < 128 && (GC[last]! & G_WORD) !== 0) {
        // Walk backward over seg2 (`[A-Za-z0-9](?:[A-Za-z0-9_.-]*[A-Za-z0-9_])?`), optionally `seg1/seg2`.
        let i = hash - 1;
        let hasAlpha = false;
        let hasShaped = false;
        while (i > minStart) {
          const c = text.charCodeAt(i - 1);
          if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) {
            if ((GC[c]! & G_ALPHA) !== 0) hasAlpha = true;
            if ((GC[c]! & G_SHAPED) !== 0) hasShaped = true;
            i -= 1;
          } else {
            break;
          }
        }
        const seg2Start = i;
        const s2c0 = text.charCodeAt(seg2Start);
        let spacedStart = -1;
        let hasSlash = false;
        if (s2c0 < 128 && (GC[s2c0]! & G_ALNUM) !== 0) {
          if (seg2Start > minStart && text.charCodeAt(seg2Start - 1) === 47) {
            const slash = seg2Start - 1;
            if (slash > minStart) {
              const s1Last = text.charCodeAt(slash - 1);
              if (s1Last < 128 && (GC[s1Last]! & G_WORD) !== 0) {
                let j = slash;
                while (j > minStart) {
                  const c = text.charCodeAt(j - 1);
                  if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) {
                    if ((GC[c]! & G_ALPHA) !== 0) hasAlpha = true;
                    if ((GC[c]! & G_SHAPED) !== 0) hasShaped = true;
                    j -= 1;
                  } else {
                    break;
                  }
                }
                const s1c0 = text.charCodeAt(j);
                if (j < slash && s1c0 < 128 && (GC[s1c0]! & G_ALNUM) !== 0) {
                  const prevOk =
                    j === 0 || text.charCodeAt(j - 1) >= 128 || (GC[text.charCodeAt(j - 1)]! & G_REF_LEFT) === 0;
                  if (prevOk) {
                    spacedStart = j;
                    hasSlash = true;
                  }
                }
              }
            }
          } else {
            const prevOk =
              seg2Start === 0 ||
              text.charCodeAt(seg2Start - 1) >= 128 ||
              (GC[text.charCodeAt(seg2Start - 1)]! & G_REF_LEFT) === 0;
            if (prevOk) spacedStart = seg2Start;
          }
        }

        if (spacedStart >= 0) {
          const numStr = text.slice(hash + 1, numEnd);
          const shaped = hasAlpha && hasShaped;
          if (hasSlash) {
            const spaced = text.slice(spacedStart, hash - 1);
            if (shaped || machineRepositories.has(spaced)) {
              out.push({
                start: spacedStart,
                end: numEnd,
                text: text.slice(spacedStart, numEnd),
                href: `https://github.com/${spaced}/${kind}/${numStr}`,
              });
            } else if (repository && !shaped) {
              out.push({
                start: hash,
                end: numEnd,
                text: text.slice(hash, numEnd),
                href: `https://github.com/${repository}/${kind}/${numStr}`,
                bare: Number(numStr),
              });
            }
          } else if (repository && !shaped) {
            out.push({
              start: hash,
              end: numEnd,
              text: text.slice(hash, numEnd),
              href: `https://github.com/${repository}/${kind}/${numStr}`,
              bare: Number(numStr),
            });
          }
          minStart = numEnd;
          hash = text.indexOf("#", numEnd);
          continue;
        }
      }
    }

    // Branch 3: bare `#N`, checking `(?<![\w./&-])`.
    const leftOk = prevCode < 0 || prevCode >= 128 || (GC[prevCode]! & G_REF_LEFT) === 0;
    if (leftOk) {
      if (repository) {
        const numStr = text.slice(hash + 1, numEnd);
        out.push({
          start: hash,
          end: numEnd,
          text: text.slice(hash, numEnd),
          href: `https://github.com/${repository}/${kind}/${numStr}`,
          bare: Number(numStr),
        });
      }
      minStart = numEnd;
      hash = text.indexOf("#", numEnd);
    } else {
      hash = text.indexOf("#", hash + 1);
    }
  }
  return out;
}

/// An agent reply's references, read by the chat's known references (githubRefsStore.ts, Rust
/// cmux-github-refs): `owner/repo#N`, a seen repository's short name (`hq#12`, `cmux-infra #12`) and
/// a bare `#N` after one in the same sentence or list are that repository's (Leo 2026-12-09, of
/// "cmux-infra #3580 and #3095" drawn as cmuxterm-hq#3095: "this was erroneously marked hq instead
/// of infra"). Any other bare `#N` is `bare`, for BareReferenceChip to resolve from the chat's
/// evidence, and needs `repository` (the caller's own) to be kept; an unknown name's `#N` is text.
function knownReferences(text: string, repository: string | undefined, kind: "issues" | "pull"): GithubReference[] {
  const out: GithubReference[] = [];
  for (const ref of scanReferences(text)) {
    const written = text.slice(ref.start, ref.end);
    if (ref.repository)
      out.push({
        start: ref.start,
        end: ref.end,
        text: written,
        href: `https://github.com/${ref.repository}/${kind}/${ref.number}`,
      });
    else if (repository)
      out.push({
        start: ref.start,
        end: ref.end,
        text: written,
        href: `https://github.com/${repository}/${kind}/${ref.number}`,
        bare: ref.number,
      });
  }
  return out;
}

/** A commit written in prose: `owner/repo@<sha>`, or a bare SHA when the repository is known. */
export type CommitReference = GithubReference & { sha: string };

/** Commits in `text`, linked to their GitHub page; a bare SHA needs `repository`, unless `bare`
 * keeps it with an empty `href` (an agent's message draws every SHA the same quiet way). */
export function commitReferences(text: string, repository?: string, bare = false): CommitReference[] {
  const len = text.length;
  if (len < 7) return [];
  const needAt = !repository && !bare;
  if (needAt && !text.includes("@")) return [];

  const out: CommitReference[] = [];
  let minStart = 0;
  if (needAt) {
    let at = text.indexOf("@");
    while (at >= 0) {
      const runStart = at + 1;
      let runEnd = runStart;
      let hasDigit = false;
      let hasAlpha = false;
      while (runEnd < len) {
        const ch = text.charCodeAt(runEnd);
        if (ch >= 48 && ch <= 57) {
          hasDigit = true;
          runEnd += 1;
        } else if (ch >= 97 && ch <= 102) {
          hasAlpha = true;
          runEnd += 1;
        } else {
          break;
        }
      }
      const runLen = runEnd - runStart;
      if (runLen >= 7 && runLen <= 40 && hasDigit && hasAlpha) {
        const rightOk =
          runEnd >= len ||
          text.charCodeAt(runEnd) >= 128 ||
          ((GC[text.charCodeAt(runEnd)]! & G_WORD) === 0 && text.charCodeAt(runEnd) !== 45);
        if (rightOk) {
          const repoStart = scanOwnerRepoBackward(text, at, minStart, G_COMMIT_LEFT);
          if (repoStart >= 0) {
            const repo = text.slice(repoStart, at);
            const sha = text.slice(runStart, runEnd);
            out.push({
              start: repoStart,
              end: runEnd,
              text: text.slice(repoStart, runEnd),
              sha,
              href: `https://github.com/${repo}/commit/${sha}`,
            });
            minStart = runEnd;
            at = text.indexOf("@", runEnd);
            continue;
          }
        }
      }
      at = text.indexOf("@", at + 1);
    }
    return out;
  }

  let i = 0;

  while (i < len) {
    const c = text.charCodeAt(i);
    if (c > 102 || c < 48 || (c > 57 && c < 97)) {
      i += 1;
      continue;
    }
    const runStart = i;
    let hasDigit = c <= 57;
    let hasAlpha = c >= 97;
    i += 1;
    while (i < len) {
      const ch = text.charCodeAt(i);
      if (ch < 128 && (GC[ch]! & G_HEX_LOWER) !== 0) {
        if (ch <= 57) hasDigit = true;
        else hasAlpha = true;
        i += 1;
      } else {
        break;
      }
    }
    const runEnd = i;
    const runLen = runEnd - runStart;
    if (runLen < 7 || runLen > 40 || !hasDigit || !hasAlpha) continue;
    // Right boundary: `(?![\w-])`
    if (runEnd < len) {
      const after = text.charCodeAt(runEnd);
      if (after < 128 && ((GC[after]! & G_WORD) !== 0 || after === 45)) continue;
    }

    // Check optional `owner/repo@` prefix before `runStart`.
    if (runStart > minStart && text.charCodeAt(runStart - 1) === 64) {
      const repoStart = scanOwnerRepoBackward(text, runStart - 1, minStart, G_COMMIT_LEFT);
      if (repoStart >= 0) {
        const repo = text.slice(repoStart, runStart - 1);
        const sha = text.slice(runStart, runEnd);
        out.push({
          start: repoStart,
          end: runEnd,
          text: text.slice(repoStart, runEnd),
          sha,
          href: `https://github.com/${repo}/commit/${sha}`,
        });
        minStart = runEnd;
      }
      continue;
    }

    if (needAt) continue;
    if (runStart > 0) {
      const prev = text.charCodeAt(runStart - 1);
      if (prev < 128 && (GC[prev]! & G_COMMIT_LEFT) !== 0) continue;
    }
    const sha = text.slice(runStart, runEnd);
    out.push({
      start: runStart,
      end: runEnd,
      text: sha,
      sha,
      href: repository ? `https://github.com/${repository}/commit/${sha}` : "",
    });
    minStart = runEnd;
  }
  return out;
}

/** A GitHub Actions run written in prose: `build N` (a nightly build number) or `run N`. */
export type RunReference = GithubReference & { source: "build" | "run"; run: number; attempt: number };

/// The repository whose nightly workflow mints build numbers (`.github/workflows/nightly.yml`,
/// "Fix this run's build number"): a build is that run's id followed by its attempt as two digits,
/// so build 4270949510401 is attempt 1 of run 42709495104. Only cmux's nightly writes them, so a
/// build links there whatever repository the chat is in.
export const NIGHTLY_REPOSITORY = "manaflow-ai/cmux";

function eqLowerAt(text: string, pos: number, lower: string): boolean {
  const n = lower.length;
  if (pos < 0 || pos + n > text.length) return false;
  for (let i = 0; i < n; i += 1) {
    const c = text.charCodeAt(pos + i);
    const l = lower.charCodeAt(i);
    if (c === l) continue;
    if (c >= 65 && c <= 90 && (c | 32) === l) continue;
    return false;
  }
  return true;
}

function skipWsBackward(text: string, end: number, minStart: number): number {
  let p = end;
  while (p > minStart && isWsChar(text, p - 1)) p -= 1;
  return p;
}

function isCommitLeftOk(text: string, pos: number): boolean {
  if (pos === 0) return true;
  const prev = text.charCodeAt(pos - 1);
  return prev >= 128 || (GC[prev]! & G_COMMIT_LEFT) === 0;
}

/** Nightly builds and Actions runs in `text`, linked to their run's page (`/attempts/N` past the
 * first). A build is cmux's nightly's (NIGHTLY_REPOSITORY); a run needs `repository`, or the one
 * it gives for the run's offset in `text`. Only the number is the link; the word before it stays
 * prose. */
const RUN_DIGITS_HINT = /[1-9][0-9]{8}/;

export function runReferences(
  text: string,
  repository?: string | ((at: number) => string | undefined),
): RunReference[] {
  const len = text.length;
  if (len < 13 || !RUN_DIGITS_HINT.test(text)) return [];

  const out: RunReference[] = [];
  let minStart = 0;
  let i = 4; // shortest prefix `"run "` is 4 chars

  while (i < len) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) {
      i += 1;
      continue;
    }
    const numStart = i;
    i += 1;
    while (i < len) {
      const ch = text.charCodeAt(i);
      if (ch >= 48 && ch <= 57) i += 1;
      else break;
    }
    const numEnd = i;
    const numLen = numEnd - numStart;
    if (numLen < 9 || numLen > 14 || c === 48) continue;

    // Right boundary: `(?![\w-]|[.,]\d)`
    if (numEnd < len) {
      const after = text.charCodeAt(numEnd);
      if (after < 128 && ((GC[after]! & G_WORD) !== 0 || after === 45)) continue;
      if ((after === 46 || after === 44) && numEnd + 1 < len) {
        const after2 = text.charCodeAt(numEnd + 1);
        if (after2 >= 48 && after2 <= 57) continue;
      }
    }

    // Walk backward across gap `(?<gap>:?\s+#?)`.
    let p = numStart;
    if (p > minStart && text.charCodeAt(p - 1) === 35) p -= 1; // optional `#`
    const wsEnd = p;
    p = skipWsBackward(text, p, minStart);
    if (p === wsEnd) continue; // mandatory `\s+`
    if (p > minStart && text.charCodeAt(p - 1) === 58) p -= 1; // optional `:`

    // Match `<word>` ending at `p`:
    //   `nightly(?:-next)?(?:\s+build)?` | `build` | `(?:re)?run(?:\s+id)?`
    let wordStart = -1;
    let isBuild = false;
    const lastLower = p > minStart ? text.charCodeAt(p - 1) | 32 : 0;

    if (lastLower === 100) {
      // `build` or `id`
      if (p - 5 >= minStart && eqLowerAt(text, p - 5, "build")) {
        const bStart = p - 5;
        isBuild = true;
        // Check for optional `nightly(?:-next)?\s+` before `build`.
        const beforeWs = skipWsBackward(text, bStart, minStart);
        if (beforeWs < bStart) {
          if (
            beforeWs - 12 >= minStart &&
            eqLowerAt(text, beforeWs - 12, "nightly-next") &&
            isCommitLeftOk(text, beforeWs - 12)
          ) {
            wordStart = beforeWs - 12;
          } else if (
            beforeWs - 7 >= minStart &&
            eqLowerAt(text, beforeWs - 7, "nightly") &&
            isCommitLeftOk(text, beforeWs - 7)
          ) {
            wordStart = beforeWs - 7;
          }
        }
        if (wordStart < 0 && isCommitLeftOk(text, bStart)) wordStart = bStart;
      } else if (p - 2 >= minStart && eqLowerAt(text, p - 2, "id")) {
        const beforeWs = skipWsBackward(text, p - 2, minStart);
        if (beforeWs < p - 2) {
          if (
            beforeWs - 5 >= minStart &&
            eqLowerAt(text, beforeWs - 5, "rerun") &&
            isCommitLeftOk(text, beforeWs - 5)
          ) {
            wordStart = beforeWs - 5;
          } else if (
            beforeWs - 3 >= minStart &&
            eqLowerAt(text, beforeWs - 3, "run") &&
            isCommitLeftOk(text, beforeWs - 3)
          ) {
            wordStart = beforeWs - 3;
          }
        }
      }
    } else if (lastLower === 110) {
      // `run` or `rerun`
      if (p - 5 >= minStart && eqLowerAt(text, p - 5, "rerun") && isCommitLeftOk(text, p - 5)) {
        wordStart = p - 5;
      } else if (p - 3 >= minStart && eqLowerAt(text, p - 3, "run") && isCommitLeftOk(text, p - 3)) {
        wordStart = p - 3;
      }
    } else if (lastLower === 121) {
      // `nightly`
      if (p - 7 >= minStart && eqLowerAt(text, p - 7, "nightly") && isCommitLeftOk(text, p - 7)) {
        wordStart = p - 7;
        isBuild = true;
      }
    } else if (lastLower === 116) {
      // `nightly-next`
      if (p - 12 >= minStart && eqLowerAt(text, p - 12, "nightly-next") && isCommitLeftOk(text, p - 12)) {
        wordStart = p - 12;
        isBuild = true;
      }
    }

    if (wordStart < 0) continue;
    minStart = numEnd;

    const number = text.slice(numStart, numEnd);
    let run = number;
    let attempt = 1;
    if (isBuild) {
      // A run id and its attempt: 11 to 14 digits, the attempt never 00.
      if (numLen < 11 || (text.charCodeAt(numEnd - 2) === 48 && text.charCodeAt(numEnd - 1) === 48)) continue;
      run = number.slice(0, -2);
      attempt = (text.charCodeAt(numEnd - 2) - 48) * 10 + (text.charCodeAt(numEnd - 1) - 48);
    } else if (numLen > 12) {
      continue;
    }
    const repo = isBuild ? NIGHTLY_REPOSITORY : typeof repository === "function" ? repository(numStart) : repository;
    if (!repo) continue;
    out.push({
      start: numStart,
      end: numEnd,
      text: number,
      source: isBuild ? "build" : "run",
      run: Number(run),
      attempt,
      href: `https://github.com/${repo}/actions/runs/${run}${attempt > 1 ? `/attempts/${attempt}` : ""}`,
    });
  }
  return out;
}

// A fenced block (to its closing fence, or the end of an unfinished one) and a code span.
const CODE = /^[ \t]*(`{3,}|~{3,})[\s\S]*?(?:^[ \t]*\1|(?![\s\S]))|(`+)[^`]*?\2/gm;
// github.com's own pages, whose first segment is not an owner (`gh auth login` prints
// github.com/login/device).
const NOT_OWNERS = new Set([
  "about",
  "apps",
  "codespaces",
  "collections",
  "contact",
  "customer-stories",
  "enterprise",
  "enterprises",
  "explore",
  "features",
  "issues",
  "join",
  "login",
  "logout",
  "marketplace",
  "new",
  "notifications",
  "orgs",
  "organizations",
  "pricing",
  "pulls",
  "search",
  "security",
  "settings",
  "site",
  "sponsors",
  "topics",
  "trending",
  "users",
]);
/** Whether `owner` (an address's first segment) can be an owner, not one of github.com's own pages. */
export const isGithubOwner = (owner: string) => !NOT_OWNERS.has(owner.toLowerCase());

/// Strips fenced code blocks and inline code spans identically to `text.replace(CODE, " ")`
/// in O(N) for standard triple-backtick fences and single-backtick spans, falling back to `CODE`
/// only for exotic multi-backtick or tilde-fence inputs.
function stripCodeForMentionedRepo(text: string): string {
  const hasBacktick = text.includes("`");
  const hasTilde = text.includes("~");
  if (!hasBacktick && !hasTilde) return text;
  if (hasTilde) return text.replace(CODE, " ");

  const len = text.length;
  let out = "";
  let copyFrom = 0;
  let i = 0;
  let atLineStart = true;

  while (i < len) {
    if (atLineStart) {
      let p = i;
      while (p < len && (text.charCodeAt(p) === 32 || text.charCodeAt(p) === 9)) p += 1;
      if (p + 2 < len && text.charCodeAt(p) === 96 && text.charCodeAt(p + 1) === 96 && text.charCodeAt(p + 2) === 96) {
        // 4+ backtick fences fall back to exact regex.
        if (p + 3 < len && text.charCodeAt(p + 3) === 96) return text.replace(CODE, " ");
        // Match `^[ \t]*```[\s\S]*?(?:^[ \t]*```|(?![\s\S]))`.
        out += text.slice(copyFrom, i) + " ";
        let closeEnd = len;
        let search = p + 3;
        while (search < len) {
          const nl = text.indexOf("\n", search);
          if (nl < 0) break;
          let q = nl + 1;
          while (q < len && (text.charCodeAt(q) === 32 || text.charCodeAt(q) === 9)) q += 1;
          if (
            q + 2 < len &&
            text.charCodeAt(q) === 96 &&
            text.charCodeAt(q + 1) === 96 &&
            text.charCodeAt(q + 2) === 96
          ) {
            closeEnd = q + 3;
            break;
          }
          search = nl + 1;
        }
        copyFrom = closeEnd;
        i = closeEnd;
        atLineStart = false;
        continue;
      }
      i = p;
      atLineStart = false;
      continue;
    }

    const nextTick = text.indexOf("`", i);
    if (nextTick < 0) break;
    const nextNl = text.indexOf("\n", i);
    if (nextNl >= 0 && nextNl < nextTick) {
      i = nextNl + 1;
      atLineStart = true;
      continue;
    }
    // Non-line-start multi-backtick run falls back to exact regex.
    if (nextTick + 1 < len && text.charCodeAt(nextTick + 1) === 96) return text.replace(CODE, " ");
    const close = text.indexOf("`", nextTick + 1);
    if (close < 0) break;
    out += text.slice(copyFrom, nextTick) + " ";
    copyFrom = close + 1;
    i = close + 1;
    atLineStart = false;
  }

  return copyFrom === 0 ? text : out + text.slice(copyFrom);
}

const MAX_MENTIONED_REPO_CACHE = 1024;
const MAX_MENTIONED_REPO_CHARS = 8192;
let mentionedRepoCurr = new Map<string, string | undefined>();
let mentionedRepoPrev = new Map<string, string | undefined>();

function lastMentionedRepoFromHash(prose: string): { at: number; repo: string } | undefined {
  const len = prose.length;
  let hash = prose.indexOf("#");
  if (hash < 0) return undefined;
  let minStart = 0;
  let lastAt = -1;
  let lastRepo: string | undefined;

  while (hash >= 0) {
    if (hash + 1 >= len) break;
    const d0 = prose.charCodeAt(hash + 1);
    if (d0 < 49 || d0 > 57) {
      hash = prose.indexOf("#", hash + 1);
      continue;
    }
    let numEnd = hash + 2;
    const numCap = Math.min(len, hash + 11);
    while (numEnd < numCap) {
      const c = prose.charCodeAt(numEnd);
      if (c >= 48 && c <= 57) numEnd += 1;
      else break;
    }
    if (numEnd < len) {
      const after = prose.charCodeAt(numEnd);
      if (after < 128 && (GC[after]! & G_WORD) !== 0) {
        hash = prose.indexOf("#", numEnd);
        continue;
      }
    }

    const prevCode = hash > 0 ? prose.charCodeAt(hash - 1) : -1;
    if (prevCode >= 0 && prevCode < 128 && (GC[prevCode]! & G_REPO_CHAR) !== 0) {
      const start = scanOwnerRepoBackward(prose, hash, minStart, G_REF_LEFT);
      if (start >= 0) {
        lastAt = start;
        lastRepo = prose.slice(start, hash);
        minStart = numEnd;
        hash = prose.indexOf("#", numEnd);
      } else {
        hash = prose.indexOf("#", hash + 1);
      }
      continue;
    }

    if (prevCode === 32 && hash - 1 > minStart) {
      const last = prose.charCodeAt(hash - 2);
      if (last < 128 && (GC[last]! & G_WORD) !== 0) {
        let i = hash - 1;
        let hasAlpha = false;
        let hasShaped = false;
        while (i > minStart) {
          const c = prose.charCodeAt(i - 1);
          if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) {
            if ((GC[c]! & G_ALPHA) !== 0) hasAlpha = true;
            if ((GC[c]! & G_SHAPED) !== 0) hasShaped = true;
            i -= 1;
          } else {
            break;
          }
        }
        const seg2Start = i;
        const s2c0 = prose.charCodeAt(seg2Start);
        let spacedStart = -1;
        let hasSlash = false;
        if (s2c0 < 128 && (GC[s2c0]! & G_ALNUM) !== 0) {
          if (seg2Start > minStart && prose.charCodeAt(seg2Start - 1) === 47) {
            const slash = seg2Start - 1;
            if (slash > minStart) {
              const s1Last = prose.charCodeAt(slash - 1);
              if (s1Last < 128 && (GC[s1Last]! & G_WORD) !== 0) {
                let j = slash;
                while (j > minStart) {
                  const c = prose.charCodeAt(j - 1);
                  if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) {
                    if ((GC[c]! & G_ALPHA) !== 0) hasAlpha = true;
                    if ((GC[c]! & G_SHAPED) !== 0) hasShaped = true;
                    j -= 1;
                  } else {
                    break;
                  }
                }
                const s1c0 = prose.charCodeAt(j);
                if (j < slash && s1c0 < 128 && (GC[s1c0]! & G_ALNUM) !== 0) {
                  const prevOk =
                    j === 0 || prose.charCodeAt(j - 1) >= 128 || (GC[prose.charCodeAt(j - 1)]! & G_REF_LEFT) === 0;
                  if (prevOk) {
                    spacedStart = j;
                    hasSlash = true;
                  }
                }
              }
            }
          } else {
            const prevOk =
              seg2Start === 0 ||
              prose.charCodeAt(seg2Start - 1) >= 128 ||
              (GC[prose.charCodeAt(seg2Start - 1)]! & G_REF_LEFT) === 0;
            if (prevOk) spacedStart = seg2Start;
          }
        }
        if (spacedStart >= 0) {
          if (hasSlash) {
            const spaced = prose.slice(spacedStart, hash - 1);
            if ((hasAlpha && hasShaped) || machineRepositories.has(spaced)) {
              lastAt = spacedStart;
              lastRepo = spaced;
            }
          }
          minStart = numEnd;
          hash = prose.indexOf("#", numEnd);
          continue;
        }
      }
    }

    const leftOk = prevCode < 0 || prevCode >= 128 || (GC[prevCode]! & G_REF_LEFT) === 0;
    if (leftOk) {
      minStart = numEnd;
      hash = prose.indexOf("#", numEnd);
    } else {
      hash = prose.indexOf("#", hash + 1);
    }
  }
  return lastRepo !== undefined ? { at: lastAt, repo: lastRepo } : undefined;
}

const MENTIONED_REPO_HASH_HINT = /#[1-9]/;

function scanMentionedRepository(text: string): string | undefined {
  if (!MENTIONED_REPO_HASH_HINT.test(text) && !text.includes("github.com/")) return undefined;
  const prose = stripCodeForMentionedRepo(text);
  const hashHit = lastMentionedRepoFromHash(prose);
  let at = hashHit ? hashHit.at : -1;
  let repository: string | undefined = hashHit?.repo;
  const len = prose.length;
  let gh = prose.indexOf("github.com/", at > 12 ? at - 12 : 0);
  while (gh >= 0) {
    // Match optional `(?:https?:\/\/)?(?:www\.)?` before `github.com/` and `(?<![\w.-])` before it.
    let matchStart = gh;
    if (matchStart >= 4 && prose.startsWith("www.", matchStart - 4)) matchStart -= 4;
    if (matchStart >= 8 && prose.startsWith("https://", matchStart - 8)) matchStart -= 8;
    else if (matchStart >= 7 && prose.startsWith("http://", matchStart - 7)) matchStart -= 7;

    let leftOk = true;
    if (matchStart > 0) {
      const prev = prose.charCodeAt(matchStart - 1);
      if (prev < 128 && ((GC[prev]! & G_WORD) !== 0 || prev === 46 || prev === 45)) leftOk = false;
    }

    if (leftOk && matchStart >= at) {
      const ownerStart = gh + 11;
      if (ownerStart < len) {
        const oc0 = prose.charCodeAt(ownerStart);
        if (oc0 < 128 && (GC[oc0]! & G_ALNUM) !== 0) {
          let p = ownerStart + 1;
          while (p < len) {
            const c = prose.charCodeAt(p);
            if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) p += 1;
            else break;
          }
          if (p < len && prose.charCodeAt(p) === 47) {
            const owner = prose.slice(ownerStart, p);
            const repoStart = p + 1;
            if (repoStart < len) {
              const rc0 = prose.charCodeAt(repoStart);
              if (rc0 < 128 && (GC[rc0]! & G_ALNUM) !== 0 && !NOT_OWNERS.has(owner.toLowerCase())) {
                let q = repoStart + 1;
                while (q < len) {
                  const c = prose.charCodeAt(q);
                  if (c < 128 && (GC[c]! & G_REPO_CHAR) !== 0) q += 1;
                  else break;
                }
                let trimmedEnd = q;
                while (trimmedEnd > repoStart && prose.charCodeAt(trimmedEnd - 1) === 46) trimmedEnd -= 1;
                if (trimmedEnd - repoStart >= 4 && prose.startsWith(".git", trimmedEnd - 4)) trimmedEnd -= 4;
                at = matchStart;
                repository = prose.slice(ownerStart, trimmedEnd);
                gh = prose.indexOf("github.com/", q);
                continue;
              }
            }
          }
        }
      }
    }
    gh = prose.indexOf("github.com/", gh + 11);
  }
  return repository;
}

/** The repository `text` mentions last in prose (`owner/repo#N` or a github.com address). */
export function mentionedRepository(text: string): string | undefined {
  if (!MENTIONED_REPO_HASH_HINT.test(text) && !text.includes("github.com/")) return undefined;
  if (text.length <= MAX_MENTIONED_REPO_CHARS && machineRepositories.size === 0) {
    const hit = mentionedRepoCurr.get(text);
    if (hit !== undefined || mentionedRepoCurr.has(text)) return hit;
    const result = mentionedRepoPrev.has(text) ? mentionedRepoPrev.get(text) : scanMentionedRepository(text);
    if (mentionedRepoCurr.size >= MAX_MENTIONED_REPO_CACHE) {
      mentionedRepoPrev = mentionedRepoCurr;
      mentionedRepoCurr = new Map();
    }
    mentionedRepoCurr.set(text, result);
    return result;
  }
  return scanMentionedRepository(text);
}

/** Releases retained prose strings from `mentionedRepository` when a chat tab hides. */
export function trimGithubReferencesForHidden(): number {
  const dropped = mentionedRepoCurr.size + mentionedRepoPrev.size;
  if (dropped === 0) return 0;
  mentionedRepoCurr = new Map();
  mentionedRepoPrev = new Map();
  return dropped;
}

/** The repository the latest of `texts` that mentions one mentions (mentionedRepository). */
export function latestMentionedRepository(texts: readonly (string | undefined)[]): string | undefined {
  for (let index = texts.length - 1; index >= 0; index--) {
    const repository = texts[index] ? mentionedRepository(texts[index]!) : undefined;
    if (repository) return repository;
  }
  return undefined;
}
