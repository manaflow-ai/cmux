import { type ReactNode } from "react";
import { GitHubMark } from "./icons";
import { UrlChip } from "../chips/LinkChips";
import { linkedText } from "../chips/linkedText";
import { softBreakNodes } from "./softBreaksModel";
import { BareReferenceChip } from "../chips/BareReferenceChip";
import { proseIds } from "./proseIds";
import { StartedSessionChip } from "../started/StartedSessionCard";
import { splitMentions } from "../started/startedSessions";
import { splitSkillText } from "./skillWords";
import { SkillWord } from "./SkillWord";
import { ToolBadge } from "../chips/ToolBadge";
import { toolOfHref, toolWords } from "../toolMentions";
import { TimeHover } from "./timeHover";
import { splitTimeTokens } from "./timeHoverModel";
import type { InlineOptions } from "./inlineMarkdown";
import { ClaimMark } from "./ClaimMark";
import { splitClaims } from "./claimMarks";
import { AnnotationRef } from "../annotations/AnnotationRef";
import { DIRECTIVE_RE } from "../annotations/annotationModel";
import { HelperLinkChip } from "./HelperLinkChip";
import type { HelperLinkIndex } from "./helperLinks";
import {
  PROSE_ANNOTATION,
  PROSE_IDS_MASK,
  PROSE_LINKS_MASK,
  PROSE_LONG_TOKEN,
  PROSE_ONLY_MASK,
  PROSE_TIME,
  scanProseFlags,
} from "./proseScan";

const GITHUB_PULL_OR_ISSUE_URL =
  /(?<![\w-])github\.com\/([A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*)\/(?:pull|issues)\/([1-9][0-9]{0,9})(?![0-9])/gi;
const GITHUB_REF_HREF = /^https:\/\/github\.com\/([^/]+\/[^/]+)\/(?:pull|issues)\/([1-9][0-9]{0,9})$/i;

function pushAll(out: ReactNode[], nodes: readonly ReactNode[]): void {
  for (let i = 0; i < nodes.length; i += 1) out.push(nodes[i]);
}

function digitCount(n: number): number {
  return n >= 1 ? Math.floor(Math.log10(n)) : 0;
}

/// Outside a transcript (`ReferenceScopeContext === null`), bare `#N` should not link to a
/// fallback repository when the same text names another repository or explicitly mentions a
/// larger-magnitude PR/issue in that repository (e.g. `manaflow-ai/cmux#87149` followed by `#1`).
function bareFallbackBounds(
  text: string,
  repository: string,
  refs: readonly { kind: string; bare?: number; href: string }[],
): { otherRepo: boolean; minDigits: number | undefined } {
  const lower = repository.toLowerCase();
  let otherRepo = false;
  let minDigits: number | undefined;
  const note = (repo: string, number: number) => {
    if (repo.toLowerCase() !== lower) {
      otherRepo = true;
      return;
    }
    const d = digitCount(number);
    minDigits = minDigits === undefined ? d : Math.min(minDigits, d);
  };
  for (let i = 0; i < refs.length; i += 1) {
    const ref = refs[i]!;
    if (ref.kind !== "reference" || ref.bare !== undefined) continue;
    const match = GITHUB_REF_HREF.exec(ref.href);
    if (match) note(match[1]!, Number(match[2]!));
  }
  if (text.includes("github.com/")) {
    GITHUB_PULL_OR_ISSUE_URL.lastIndex = 0;
    for (let match = GITHUB_PULL_OR_ISSUE_URL.exec(text); match !== null; match = GITHUB_PULL_OR_ISSUE_URL.exec(text)) {
      note(match[1]!, Number(match[2]!));
    }
  }
  return { otherRepo, minDigits };
}

function linkedGithubText(
  text: string,
  key: string,
  repository?: string,
  enabled = true,
  quietCommits = false,
  bare = true,
  links = true,
  helpers?: HelperLinkIndex,
  allowBareFallback = true,
  flags?: number,
): ReactNode[] {
  // A link's label: its paths and URLs are its text, inside the link's one chip.
  if (!links) return [text];
  const hasHelpers = Boolean(helpers?.targets.length);
  if ((!enabled && !hasHelpers) || (flags !== undefined && !hasHelpers && (flags & PROSE_IDS_MASK) === 0)) {
    return flags !== undefined && (flags & PROSE_LINKS_MASK) === 0 ? [text] : linkedText(text, key, flags);
  }
  // Every id the prose names, in reading order (proseIds.ts): a child helper, a pull request or
  // issue, a commit, a nightly build or an Actions run. An id inside a URL or a path is part of it.
  const refs = proseIds(text, { repository, quietCommits, bare, github: enabled, helpers }, flags);
  if (!refs.length) {
    return flags !== undefined && (flags & PROSE_LINKS_MASK) === 0 ? [text] : linkedText(text, key, flags);
  }
  const fallbackRepo = allowBareFallback ? repository : undefined;
  let hasBare = false;
  if (fallbackRepo !== undefined) {
    for (let i = 0; i < refs.length; i += 1) {
      const ref = refs[i]!;
      if (ref.kind === "reference" && ref.bare !== undefined) {
        hasBare = true;
        break;
      }
    }
  }
  const bounds = hasBare ? bareFallbackBounds(text, fallbackRepo!, refs) : undefined;
  const out: ReactNode[] = [];
  const noLinks = flags !== undefined && (flags & PROSE_LINKS_MASK) === 0;
  let at = 0;
  for (let index = 0; index < refs.length; index += 1) {
    const reference = refs[index]!;
    if (reference.start > at) {
      const slice = text.slice(at, reference.start);
      if (noLinks) out.push(slice);
      else pushAll(out, linkedText(slice, `${key}-${index}-before`, flags));
    }
    if (reference.kind === "helper")
      out.push(
        <HelperLinkChip key={`${key}-${index}`} helper={reference.helper}>
          {reference.text}
        </HelperLinkChip>,
      );
    else if (reference.kind === "commit" && reference.quiet)
      out.push(
        reference.href ? (
          <a key={`${key}-${index}`} className="cv-sha" href={reference.href} rel="noreferrer">
            {reference.text}
          </a>
        ) : (
          <span key={`${key}-${index}`} className="cv-sha">
            {reference.text}
          </span>
        ),
      );
    else if (reference.kind === "reference" && reference.bare) {
      // A bare `#N` names the repository the transcript's evidence says, not only `repository`.
      const bareRepo =
        fallbackRepo &&
        !bounds?.otherRepo &&
        (bounds?.minDigits === undefined || digitCount(reference.bare) >= bounds.minDigits)
          ? fallbackRepo
          : undefined;
      out.push(
        <BareReferenceChip
          key={`${key}-${index}`}
          number={reference.bare}
          repository={bareRepo}
          text={reference.text}
        />,
      );
    } else
      out.push(
        <UrlChip
          key={`${key}-${index}`}
          href={reference.href}
          reference={reference.kind === "run"}
          icon={<GitHubMark size={14} className="cv-link__icon cv-link__icon--gh" />}
        >
          {reference.text}
        </UrlChip>,
      );
    at = reference.end;
  }
  if (at < text.length) {
    const tail = text.slice(at);
    if (noLinks) out.push(tail);
    else pushAll(out, linkedText(tail, `${key}-after`, flags));
  }
  return out;
}

function appendLinkedFragment(
  out: ReactNode[],
  fragment: string,
  key: string,
  opts: InlineOptions,
  hasHelpers: boolean,
): void {
  const fragmentFlags = scanProseFlags(fragment);
  if ((fragmentFlags & PROSE_ONLY_MASK) === 0 && !hasHelpers) {
    out.push(fragment);
    return;
  }
  const nodes = linkedGithubText(
    fragment,
    key,
    opts.githubRepository,
    opts.linkGithubReferences !== false,
    opts.commits === "quiet",
    opts.linkBareReferences !== false,
    !opts.insideLink,
    opts.helpers,
    opts.allowBareFallback !== false,
    fragmentFlags,
  );
  pushAll(out, (fragmentFlags & PROSE_LONG_TOKEN) !== 0 ? softBreakNodes(nodes, key) : nodes);
}

/// Plain prose: a started chat's name is its chip; the rest links GitHub references and URLs.
export function proseText(text: string, key: string, opts: InlineOptions, preScannedFlags?: number): ReactNode[] {
  const flags = preScannedFlags ?? scanProseFlags(text);
  const hasTools = Boolean(opts.tools);
  const hasClaims = Boolean(opts.claims?.length);
  const hasStarted = Boolean(opts.started?.mentions.length);
  const hasSkills = Boolean(opts.skills?.size);
  const hasHelpers = Boolean(opts.helpers?.targets.length);
  if ((flags & PROSE_ONLY_MASK) === 0 && !hasTools && !hasClaims && !hasStarted && !hasSkills && !hasHelpers) {
    return [text];
  }
  // A reply's `:cmux-annotation{index="N" id="ID"}` draws as "Annotation N" (annotations/AnnotationRef.tsx).
  if ((flags & PROSE_ANNOTATION) !== 0 && text.includes(":cmux-annotation{")) {
    const out: ReactNode[] = [];
    let at = 0;
    let index = 0;
    DIRECTIVE_RE.lastIndex = 0;
    for (let match = DIRECTIVE_RE.exec(text); match !== null; match = DIRECTIVE_RE.exec(text)) {
      if (match.index > at) {
        const savedLastIndex = DIRECTIVE_RE.lastIndex;
        try {
          pushAll(out, proseText(text.slice(at, match.index), `${key}-an${index}`, opts));
        } finally {
          DIRECTIVE_RE.lastIndex = savedLastIndex;
        }
      }
      out.push(<AnnotationRef key={`${key}-ar${index++}`} index={Number(match[1])} id={match[2] || undefined} />);
      at = match.index + match[0].length;
    }
    if (index) {
      if (at < text.length) pushAll(out, proseText(text.slice(at), `${key}-ant`, opts));
      return out;
    }
  }
  // A sent prompt's `@computer-use` / `@browser-use` draws as its badge (chips/ToolBadge.tsx).
  if (opts.tools) {
    const tools = toolWords(text);
    if (tools.length) {
      const rest = { ...opts, tools: undefined };
      const out: ReactNode[] = [];
      let at = 0;
      for (let index = 0; index < tools.length; index += 1) {
        const word = tools[index]!;
        if (word.start > at) pushAll(out, proseText(text.slice(at, word.start), `${key}-tw${index}`, rest));
        out.push(<ToolBadge key={`${key}-tb${index}`} tool={toolOfHref(word.href)!.id} />);
        at = word.end;
      }
      if (at < text.length) pushAll(out, proseText(text.slice(at), `${key}-twt`, rest));
      return out;
    }
  }
  // A checked claim's phrase draws inside its mark (ClaimMark.tsx), the rest as any prose.
  if (opts.claims?.length) {
    const pieces = splitClaims(text, opts.claims);
    if (pieces.length > 1 || typeof pieces[0] !== "string") {
      const plain = { ...opts, claims: undefined };
      const out: ReactNode[] = [];
      for (let at = 0; at < pieces.length; at += 1) {
        const piece = pieces[at]!;
        if (typeof piece === "string") {
          pushAll(out, proseText(piece, `${key}-c${at}`, plain));
        } else {
          out.push(
            <ClaimMark key={`${key}-c${at}`} claim={piece.claim}>
              {proseText(piece.text, `${key}-c${at}-t`, plain)}
            </ClaimMark>,
          );
        }
      }
      return out;
    }
  }
  if ((flags & PROSE_TIME) === 0 && !hasStarted && !hasSkills) {
    const nodes = linkedGithubText(
      text,
      `${key}-0`,
      opts.githubRepository,
      opts.linkGithubReferences !== false,
      opts.commits === "quiet",
      opts.linkBareReferences !== false,
      !opts.insideLink,
      opts.helpers,
      opts.allowBareFallback !== false,
      flags,
    );
    return (flags & PROSE_LONG_TOKEN) !== 0 ? softBreakNodes(nodes, `${key}-0`) : nodes;
  }
  const out: ReactNode[] = [];
  let index = 0;
  const parts = splitTimeTokens(text);
  if (!hasStarted && !hasSkills) {
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i]!;
      if (typeof part !== "string") {
        out.push(<TimeHover key={`${key}-${index++}`} token={part} />);
        continue;
      }
      const current = `${key}-${index++}`;
      appendLinkedFragment(out, part, current, opts, hasHelpers);
    }
    return out;
  }
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (typeof part !== "string") {
      out.push(<TimeHover key={`${key}-${index++}`} token={part} />);
      continue;
    }
    const pieces = opts.started?.mentions.length ? splitMentions(part, opts.started.mentions) : [part];
    for (let p = 0; p < pieces.length; p += 1) {
      const piece = pieces[p]!;
      const current = `${key}-${index++}`;
      if (typeof piece !== "string") {
        out.push(
          <StartedSessionChip key={current} mention={piece.mention} text={piece.text} onOpen={opts.started!.open} />,
        );
        continue;
      }
      if (opts.skills?.size) {
        const words = splitSkillText(piece, opts.skills);
        if (words.length > 1 || typeof words[0] !== "string") {
          for (let at = 0; at < words.length; at += 1) {
            const word = words[at]!;
            if (typeof word === "string") {
              appendLinkedFragment(out, word, `${current}-${at}`, opts, hasHelpers);
            } else {
              out.push(<SkillWord key={`${current}-${at}`} {...word} />);
            }
          }
          continue;
        }
      }
      appendLinkedFragment(out, piece, current, opts, hasHelpers);
    }
  }
  return out;
}
