import { type ReactNode } from "react";
import { ScheduledTasksLink } from "./ScheduledTasksLink";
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
import { hasTimeToken, splitTimeTokens } from "./timeHoverModel";
import type { InlineOptions } from "./inlineMarkdown";
import { ClaimMark } from "./ClaimMark";
import { splitClaims } from "./claimMarks";
import { AnnotationRef } from "../annotations/AnnotationRef";
import { DIRECTIVE_RE } from "../annotations/annotationModel";
import { HelperLinkChip } from "./HelperLinkChip";
import type { HelperLinkIndex } from "./helperLinks";

function linkedGithubText(
  text: string,
  key: string,
  repository?: string,
  enabled = true,
  quietCommits = false,
  bare = true,
  links = true,
  helpers?: HelperLinkIndex,
): ReactNode[] {
  // A link's label: its paths and URLs are its text, inside the link's one chip.
  if (!links) return [text];
  if (!enabled && !helpers?.targets.length) return linkedText(text, key);
  // Every id the prose names, in reading order (proseIds.ts): a child helper, a pull request or
  // issue, a commit, a nightly build or an Actions run. An id inside a URL or a path is part of it.
  const refs = proseIds(text, { repository, quietCommits, bare, github: enabled, helpers });
  if (!refs.length) return linkedText(text, key);
  const out: ReactNode[] = [];
  let at = 0;
  refs.forEach((reference, index) => {
    if (reference.start > at) out.push(...linkedText(text.slice(at, reference.start), `${key}-${index}-before`));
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
    else if (reference.kind === "reference" && reference.bare)
      // A bare `#N` names the repository the transcript's evidence says, not only `repository`.
      out.push(
        <BareReferenceChip
          key={`${key}-${index}`}
          number={reference.bare}
          href={repository ? `https://github.com/${repository}/pull/${reference.bare}` : undefined}
          text={reference.text}
        />,
      );
    else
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
  });
  if (at < text.length) out.push(...linkedText(text.slice(at), `${key}-after`));
  return out;
}

// The provider sends a request for the signed-in user's list, without any task rows.
// Accept only the empty request. Never take a link destination from the payload.
const TASK_LIST = /\uE200genui\uE202[ \t]*\{[ \t]*"list_automations"[ \t]*:[ \t]*\{[ \t]*\}[ \t]*\}[ \t]*\uE201/g;

/// Plain prose: a started chat's name is its chip; the rest links GitHub references and URLs.
export function proseText(text: string, key: string, opts: InlineOptions): ReactNode[] {
  if (!opts.insideLink && !opts.tools && text.includes("\uE200")) {
    // Don't flash the control sequence as its tokens arrive. A truncated final
    // reply or a different widget remains literal.
    if (opts.streaming) {
      const start = text.lastIndexOf("\uE200");
      const pending = text.slice(start).replace(/[ \t]/g, "");
      if ('\uE200genui\uE202{"list_automations":{}}\uE201'.startsWith(pending) && !pending.endsWith("\uE201")) {
        text = text.slice(0, start);
      }
    }
    const parts = text.split(TASK_LIST);
    if (parts.length > 1) {
      const out: ReactNode[] = [];
      parts.forEach((part, index) => {
        if (index) out.push(<ScheduledTasksLink key={`${key}-tasks${index}`} />);
        if (part) out.push(...proseText(part, `${key}-part${index}`, opts));
      });
      return out;
    }
  }
  // A reply's `:cmux-annotation{index="N" id="ID"}` draws as "Annotation N" (annotations/AnnotationRef.tsx).
  if (text.includes(":cmux-annotation{")) {
    const out: ReactNode[] = [];
    let at = 0;
    let index = 0;
    for (const match of text.matchAll(DIRECTIVE_RE)) {
      if (match.index > at) out.push(...proseText(text.slice(at, match.index), `${key}-an${index}`, opts));
      out.push(<AnnotationRef key={`${key}-ar${index++}`} index={Number(match[1])} id={match[2] || undefined} />);
      at = match.index + match[0].length;
    }
    if (index) {
      if (at < text.length) out.push(...proseText(text.slice(at), `${key}-ant`, opts));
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
      tools.forEach((word, index) => {
        if (word.start > at) out.push(...proseText(text.slice(at, word.start), `${key}-tw${index}`, rest));
        out.push(<ToolBadge key={`${key}-tb${index}`} tool={toolOfHref(word.href)!.id} />);
        at = word.end;
      });
      if (at < text.length) out.push(...proseText(text.slice(at), `${key}-twt`, rest));
      return out;
    }
  }
  // A checked claim's phrase draws inside its mark (ClaimMark.tsx), the rest as any prose.
  if (opts.claims?.length) {
    const pieces = splitClaims(text, opts.claims);
    if (pieces.length > 1 || typeof pieces[0] !== "string") {
      const plain = { ...opts, claims: undefined };
      return pieces.flatMap((piece, at): ReactNode[] =>
        typeof piece === "string"
          ? proseText(piece, `${key}-c${at}`, plain)
          : [
              <ClaimMark key={`${key}-c${at}`} claim={piece.claim}>
                {proseText(piece.text, `${key}-c${at}-t`, plain)}
              </ClaimMark>,
            ],
      );
    }
  }
  if (!hasTimeToken(text) && !opts.started?.mentions.length && !opts.skills?.size) {
    return softBreakNodes(
      linkedGithubText(
        text,
        `${key}-0`,
        opts.githubRepository,
        opts.linkGithubReferences !== false,
        opts.commits === "quiet",
        opts.linkBareReferences !== false,
        !opts.insideLink,
        opts.helpers,
      ),
      `${key}-0`,
    );
  }
  const out: ReactNode[] = [];
  let index = 0;
  for (const part of splitTimeTokens(text)) {
    if (typeof part !== "string") {
      out.push(<TimeHover key={`${key}-${index++}`} token={part} />);
      continue;
    }
    const pieces = opts.started?.mentions.length ? splitMentions(part, opts.started.mentions) : [part];
    out.push(
      ...pieces.flatMap((piece): ReactNode[] => {
        const current = `${key}-${index++}`;
        if (typeof piece === "string" && opts.skills?.size) {
          const words = splitSkillText(piece, opts.skills);
          if (words.length > 1 || typeof words[0] !== "string")
            return words.flatMap((word, at): ReactNode[] =>
              typeof word === "string"
                ? softBreakNodes(
                    linkedGithubText(
                      word,
                      `${current}-${at}`,
                      opts.githubRepository,
                      opts.linkGithubReferences !== false,
                      opts.commits === "quiet",
                      opts.linkBareReferences !== false,
                      !opts.insideLink,
                      opts.helpers,
                    ),
                    `${current}-${at}`,
                  )
                : [<SkillWord key={`${current}-${at}`} {...word} />],
            );
        }
        return typeof piece === "string"
          ? softBreakNodes(
              linkedGithubText(
                piece,
                current,
                opts.githubRepository,
                opts.linkGithubReferences !== false,
                opts.commits === "quiet",
                opts.linkBareReferences !== false,
                !opts.insideLink,
                opts.helpers,
              ),
              current,
            )
          : [
              <StartedSessionChip
                key={current}
                mention={piece.mention}
                text={piece.text}
                onOpen={opts.started!.open}
              />,
            ];
      }),
    );
  }
  return out;
}
