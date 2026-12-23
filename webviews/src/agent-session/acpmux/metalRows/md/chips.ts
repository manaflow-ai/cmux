// How the app reads each chip a reply draws (chips/LinkChips.tsx and its neighbours): the same decisions the
// components make, from the same functions and stores, as words, an icon and what a press does.
import { hasAgentMark } from "../../../shared/AgentMark";
import { AnnotationRef } from "../../annotations/AnnotationRef";
import { sentAnnotation } from "../../annotations/annotationModel";
import { BareReferenceChip } from "../../chips/BareReferenceChip";
import { CmuxLinkChip } from "../../chips/CmuxLinkChip";
import { cmuxLinkLook } from "../../chips/cmuxLinkLook.experiment";
import { CMUX_LINK_ICONS, cmuxLinkInfo, cmuxLinkQuery } from "../../chips/cmuxLinkResolve";
import { FileKindIcon } from "../../chips/FileKindIcon";
import { fileKindGlyph } from "../../chips/fileKindIconModel";
import { foreignFileLabel, githubRefLabel, urlChipWords } from "../../chips/linkChipsModel";
import { ElsewhereChip, ForeignFileRef, PathChip, SiblingFileChip, UrlChip } from "../../chips/LinkChips";
import { askPath, pathAnswer } from "../../chips/linkStore";
import { isNamedFile, pathReadsAsText } from "../../chips/pathLook";
import { isDeniedPath, pathName } from "../../chips/paths";
import { ReplyFoldersContext } from "../../chips/replyFolders";
import { ToolBadge } from "../../chips/ToolBadge";
import { bareReferenceHref } from "../../conversation/bareReferenceHref";
import { ClaimMark } from "../../conversation/ClaimMark";
import { cmuxLinkTarget, type CmuxLinkTarget } from "../../conversation/cmuxLinks";
import { HelperLinkChip } from "../../conversation/HelperLinkChip";
import { helperChipWords } from "../../conversation/helperLinks";
import { ArxivMark, GitHubMark, Globe } from "../../conversation/icons";
import { InlineImage } from "../../conversation/InlineImage";
import { MathInline } from "../../conversation/Math";
import { SessionRefCode } from "../../conversation/SessionRef";
import { agentRef, knownSessionRef, resolveSessionRef, sessionRefsResolve } from "../../conversation/sessionRefs";
import { SkillWord } from "../../conversation/SkillWord";
import { CodeBroken, SoftBroken } from "../../conversation/softBreaks";
import { TimeHover } from "../../conversation/timeHover";
import { experimentArm } from "../../../../experiments/experiment";
import { NeedsYouLink } from "../../needsYou/NeedsYouLink";
import { NEEDS_YOU_ICON } from "../../needsYou/NeedsYouMark";
import { StartedSessionChip } from "../../started/StartedSessionCard";
import { SUBAGENT_FALLBACK } from "../../subagents/agentIdentityModel";
import { TOOL_HREF_PREFIX, toolOfHref } from "../../toolMentions";
import { isValidElement, type ReactNode } from "react";
import { pictureOf } from "./pictures";
import { chipOf, CODE, reads, readsTag, readsThrough, spansOf, type At, type TagProps } from "./spans";
import type { MetalSpan } from "./schema";

/** The host's answer about `path`, and an ask for it when nobody asked yet. */
export function hostPath(path: string, { reading }: At) {
  if (!reading.env.readOnly && reading.answer(() => pathAnswer(path).state) === "unasked")
    reading.asks.push(() => askPath(path));
  return pathAnswer(path);
}

/** Another machine's files are never asked about here. */
export const isAway = ({ reading: { env, place } }: At) => place.host !== undefined || env.readOnly;

export const fileIcon = (path: string, { reading }: At) => fileKindGlyph(path, reading.env.fileIcon);

function elsewhere(path: string, label: ReactNode, at: At): MetalSpan {
  const { env, place } = at.reading;
  const title = place.host
    ? env.t("message.fileOnHost", { host: place.host, path })
    : env.t("message.fileElsewhere", { path });
  return chipOf(label ?? pathName(path), at, { chip: "elsewhere", icon: fileIcon(path, at), path, title });
}

type PathProps = Parameters<typeof PathChip>[0];

function pathChip({ path, line, label, written }: PathProps, at: At): MetalSpan[] {
  if (isDeniedPath(path)) return spansOf(written ?? label ?? path, at);
  if (isAway(at)) return [elsewhere(path, label, at)];
  const { info, policy } = hostPath(path, at);
  if (pathReadsAsText(info, policy)) return spansOf(written ?? label ?? path, at);
  const outside = info?.place === "outside";
  return [
    chipOf(label ?? pathName(path), at, {
      chip: outside ? "outside" : "path",
      icon: (info?.folder ?? path.endsWith("/")) ? "folder" : fileIcon(path, at),
      path,
      press: `path:${policy.supportsFileLine && line ? line : ""}:${path}`,
      title: outside ? `${at.reading.env.t("chip.outsideProject")}\n${path}` : path,
    }),
  ];
}

reads(PathChip, pathChip);
reads(ElsewhereChip, ({ path, label }, at) => [elsewhere(path, label, at)]);
reads(SiblingFileChip, ({ name, folders, fallback }, at) => {
  const candidates = folders ?? at.folders;
  if (!isAway(at))
    for (const folder of candidates) {
      const path = `${folder}${name}`;
      const { info, answered, policy } = hostPath(path, at);
      if (isNamedFile(path, info, policy)) return pathChip({ path, written: name }, at);
      // Not answered yet: the next folder is asked about only once this one has none.
      if (!answered) break;
    }
  return spansOf(fallback ?? name, at);
});
reads(ForeignFileRef, ({ id }, at) => [
  chipOf(foreignFileLabel(id), at, {
    chip: "foreign",
    icon: "security.lock",
    after: at.reading.env.t("message.foreignFile"),
  }),
]);

/** An agent link opens the reader's own chat, which the page knows (sessionRefModel.ts `useAgentLinkClick`). */
function agentPress(href: string, { reading: { env } }: At): { press: string } | undefined {
  const ref = agentRef(href);
  const opens = !env.readOnly && env.subsessions !== null && sessionRefsResolve();
  return opens && ref?.kind === "link" && ref.query ? { press: `link:${href}` } : undefined;
}

/** The glyph a link's icon element draws; a plain web link has none in the line. */
function markOf(icon: ReactNode, at: At): string | undefined {
  if (!isValidElement<{ path?: string }>(icon) || icon.type === Globe) return undefined;
  if (icon.type === GitHubMark) return "github";
  if (icon.type === ArxivMark) return "arxiv";
  return icon.type === FileKindIcon && icon.props.path ? fileIcon(icon.props.path, at) : undefined;
}

const urlChip = ({ href, icon, reference, children }: Parameters<typeof UrlChip>[0], at: At): MetalSpan[] => {
  const ref = githubRefLabel(href) !== undefined;
  const mark = ref ? "github" : markOf(icon, at);
  return [
    chipOf(urlChipWords(href, children), at, {
      chip: ref || reference ? "ref" : "web",
      ...(mark && { icon: mark }),
      href,
      ...agentPress(href, at),
    }),
  ];
};
reads(UrlChip, urlChip);
reads(BareReferenceChip, ({ number, repository, href, text }, at) => {
  const { scope } = at.reading.place;
  const link = at.reading.answer(() => bareReferenceHref(scope, number, { repository, href }));
  return link ? urlChip({ href: link, icon: null, reference: true, children: text }, at) : spansOf(text, at);
});

/** What a cmux link names now, and an ask of acpmux for a chat the list does not have. */
function linkInfo(href: string, target: CmuxLinkTarget, { reading }: At) {
  const store = reading.env.sessions;
  const query = cmuxLinkQuery(href, target, store);
  const known = () => (query ? knownSessionRef(query) : undefined);
  if (query && reading.answer(known) === undefined) reading.asks.push(() => void resolveSessionRef(query));
  const info = () => cmuxLinkInfo(target, store, known());
  // Its parts, as the object is another each time.
  const found = info();
  reading.answer(() => {
    const now = info();
    return now && `${now.title}\n${now.host ?? ""}\n${now.harness ?? ""}`;
  });
  return found;
}

reads(CmuxLinkChip, ({ href, fallback, look, label }, at) => {
  const target = cmuxLinkTarget(href);
  const shown = look ?? experimentArm(cmuxLinkLook);
  const info = target && shown !== "link" ? linkInfo(href, target, at) : undefined;
  if (!info) return spansOf(fallback, at);
  const mark = info.kind === "chat" && info.harness && hasAgentMark(info.harness) ? `agent:${info.harness}` : undefined;
  return [
    chipOf(label ?? info.title, at, {
      chip: "place",
      icon: mark ?? CMUX_LINK_ICONS[info.kind],
      href,
      ...(shown === "icon-title-host" && info.host && { after: info.host }),
      ...(label === undefined && { copy: href }),
      ...(href.startsWith("https:") && agentPress(href, at)),
    }),
  ];
});
reads(StartedSessionChip, ({ mention, text }, at) => [
  chipOf(text, at, { chip: "session", press: `session:${mention.sessionId}` }),
]);
reads(HelperLinkChip, ({ helper, written, children }, at) => {
  const { title, tip, under } = helperChipWords(
    helper,
    written ?? (typeof children === "string" ? children : undefined),
  );
  return [
    chipOf(title ?? children, at, {
      chip: "helper",
      icon:
        helper.harness && hasAgentMark(helper.harness)
          ? `agent:${helper.harness}`
          : helper.kind === "subagent"
            ? SUBAGENT_FALLBACK
            : "agent.chat",
      press: `helper:${helper.id}`,
      ...(tip && { title: under ? `${tip}\n${under}` : tip }),
    }),
  ];
});
reads(SessionRefCode, ({ text, agentRef: ref, fallback }, at) => {
  const { env } = at.reading;
  const opens = !env.readOnly && env.subsessions !== null && sessionRefsResolve();
  const code = { ...at, f: at.f | CODE };
  if (ref.kind === "link")
    return [chipOf(text, code, { chip: "session", href: ref.href, ...agentPress(ref.href, at) })];
  if (!opens) return spansOf(fallback, at);
  const { query } = ref;
  const session = at.reading.answer(() => env.subsessions!.store.find(query) ?? knownSessionRef(query)?.sessionId);
  if (session) return [chipOf(text, code, { chip: "session", press: `session:${session}` })];
  if (at.reading.answer(() => knownSessionRef(query)) === undefined)
    at.reading.asks.push(() => void resolveSessionRef(query));
  return spansOf(fallback, at);
});
reads(NeedsYouLink, ({ ask, children }, at) => [
  chipOf(children, at, { chip: "ask", icon: NEEDS_YOU_ICON, press: `ask:${ask}` }),
]);
reads(AnnotationRef, ({ index, id }, at) => [
  chipOf(at.reading.env.t("annotation.label", { number: index }), at, {
    chip: "annotation",
    ...(at.reading.answer(() => sentAnnotation(index, id) !== undefined) && {
      press: `annotation:${index}:${id ?? ""}`,
    }),
  }),
]);
reads(TimeHover, ({ token }, at) => [chipOf(token.source, at, { chip: "time", at: token.at })]);
reads(SkillWord, ({ word }, at) => [chipOf(word, at, { chip: "skill" })]);
reads(ToolBadge, ({ tool }, at) => {
  const info = toolOfHref(TOOL_HREF_PREFIX + tool)!;
  const { t } = at.reading.env;
  return [chipOf(t(info.label), at, { chip: "tool", icon: info.icon, title: t(info.hint) })];
});
reads(ClaimMark, ({ claim, children }, at) => {
  const press = claim.toolCallId ? { press: `call:${claim.toolCallId}` } : {};
  return spansOf(children, at).map((span) => ({
    ...press,
    ...(typeof span === "string" ? { t: span } : span),
    claim: claim.verdict,
  }));
});
reads(MathInline, ({ tex, display }, at) => [
  { t: display ? `$$${tex}$$` : `$${tex}$`, tex, ...(at.f && { f: at.f }), ...(display && { block: true as const }) },
]);
reads(InlineImage, ({ source, opts }, at) => {
  const read = pictureOf(source, opts, at);
  return Array.isArray(read) ? read : [{ t: "", pic: read }];
});
reads(CodeBroken, ({ text }, at) => spansOf(text, at));
reads(SoftBroken, ({ text }, at) => spansOf(text, at));

// A link's label names no files of its own (inlineMarkdown.tsx `linkLabel`).
readsThrough<{ value: readonly string[]; children?: ReactNode }>(ReplyFoldersContext.Provider, ({ value }, at) => ({
  ...at,
  folders: value,
}));

/** A chip drawn as a bare link: its icon first, then its words. */
const linked = (chip: "app" | "file") => {
  return ({ href, children }: TagProps, at: At): MetalSpan[] => {
    const [icon, ...words] = chip === "app" ? [undefined, children] : (children as ReactNode[]);
    const mark = markOf(icon, at);
    return [chipOf(words, at, { chip, ...(mark && { icon: mark }), ...(href && { href }) })];
  };
};
readsTag("a", "is-app", linked("app"));
readsTag("span", "is-file", linked("file"));
for (const tag of ["a", "span"])
  readsTag(tag, "cv-sha", ({ href, children }, at) => [chipOf(children, at, { chip: "sha", ...(href && { href }) })]);
readsTag("sup", "cv-fnref", ({ children }, at) => {
  const number = isValidElement<TagProps>(children) ? children.props.children : children;
  return [chipOf(number, at, { chip: "note" })];
});
