import { type ReactNode } from "react";
import { foreignFileIds, pathName, textLinks } from "./paths";
import { bareFileNames } from "./replyFolders";
import { githubRefLabel } from "./linkChipsModel";
import { ForeignFileRef, PathChip, UrlChip, SiblingFileChip } from "./LinkChips";
import { CmuxLinkChip } from "./CmuxLinkChip";
import { cmuxLinkTarget } from "../conversation/cmuxLinks";
import { deeplinks } from "../composer/deeplinks";
import { SoftBroken } from "../conversation/softBreaks";
import { PROSE_DOT_ALPHA, PROSE_LIBFILE, PROSE_LINKS_MASK, PROSE_SCHEME, PROSE_SLASH } from "../conversation/proseScan";

/// Plain reply text with its paths and URLs as chips (D4); `key` prefixes the chips' keys. A cmux
/// app link (`cmux://workspace/ws_…`, `cmux-nightly://agent/…`) draws as what it names, else as a
/// link the host opens in the app (CmuxLinkChip.tsx), never as a path.
function appendNodes(target: ReactNode[], nodes: readonly ReactNode[]): void {
  for (let i = 0; i < nodes.length; i += 1) target.push(nodes[i]!);
}

export function linkedText(text: string, key: string, preScannedFlags?: number): ReactNode[] {
  if (preScannedFlags !== undefined && (preScannedFlags & PROSE_LINKS_MASK) === 0) return [text];
  if ((preScannedFlags === undefined || (preScannedFlags & PROSE_SCHEME) !== 0) && text.includes("://")) {
    const raw = deeplinks(text);
    let app: typeof raw | undefined;
    for (let i = 0; i < raw.length; i += 1) {
      const link = raw[i]!;
      if (!link.href.startsWith("https:")) {
        if (!app) app = [];
        app.push(link);
      }
    }
    if (app) {
      const out: ReactNode[] = [];
      let at = 0;
      for (let index = 0; index < app.length; index += 1) {
        const link = app[index]!;
        if (link.start > at) appendNodes(out, webLinkedText(text.slice(at, link.start), `${key}-${index}-app-before`));
        out.push(
          <CmuxLinkChip
            key={`${key}-${index}-app`}
            href={link.href}
            fallback={
              <a className="cv-link is-app" href={link.href}>
                <SoftBroken text={link.href} />
              </a>
            }
          />,
        );
        at = link.end;
      }
      if (at < text.length) appendNodes(out, webLinkedText(text.slice(at), `${key}-app-after`));
      return out;
    }
  }
  return webLinkedText(text, key, preScannedFlags);
}

function webLinkedText(text: string, key: string, flags?: number): ReactNode[] {
  const links = flags === undefined || (flags & PROSE_SLASH) !== 0 ? textLinks(text) : undefined;
  if (!links || links.length === 0) return namedText(text, key, flags);
  const out: ReactNode[] = [];
  let at = 0;
  for (let index = 0; index < links.length; index += 1) {
    const link = links[index]!;
    if (link.start > at) appendNodes(out, namedText(text.slice(at, link.start), `${key}-${index}-names`));
    out.push(
      link.kind === "path" ? (
        <PathChip
          key={`${key}-${index}`}
          path={link.path!}
          line={link.line}
          written={link.value}
          label={link.line ? `${pathName(link.path!)}:${link.line}` : undefined}
        />
      ) : link.value.includes("/deeplink/") && cmuxLinkTarget(link.value) ? (
        // cmux.com's agent link: the chat it names, once the page knows it.
        <CmuxLinkChip
          key={`${key}-${index}`}
          href={link.value}
          fallback={<UrlChip href={link.value}>{link.value}</UrlChip>}
        />
      ) : (
        <UrlChip key={`${key}-${index}`} href={link.value}>
          {githubRefLabel(link.value) ?? link.value}
        </UrlChip>
      ),
    );
    at = link.end;
  }
  if (at < text.length) appendNodes(out, namedText(text.slice(at), `${key}-names`));
  return out;
}

/// `text` with each foreign file id (`foreignFileIds`) as its `ForeignFileRef`, the rest drawn by
/// `rest`. `ids`: the text's ids when the caller found them already.
export function withForeignFiles(
  text: string,
  key: string,
  rest: (piece: string, key: string) => ReactNode[],
  ids = foreignFileIds(text),
): ReactNode[] {
  if (!ids.length) return rest(text, key);
  const out: ReactNode[] = [];
  let at = 0;
  for (let index = 0; index < ids.length; index += 1) {
    const id = ids[index]!;
    if (id.start > at) appendNodes(out, rest(text.slice(at, id.start), `${key}-${index}-text`));
    out.push(<ForeignFileRef key={`${key}-${index}-foreign`} id={id.value} />);
    at = id.end;
  }
  if (at < text.length) appendNodes(out, rest(text.slice(at), `${key}-foreign-tail`));
  return out;
}

/// Text between a reply's paths: each bare file name may be a file in a folder the reply names.
function namedText(text: string, key: string, flags?: number): ReactNode[] {
  if (flags !== undefined) {
    const checkForeign = (flags & (PROSE_SCHEME | PROSE_LIBFILE)) !== 0;
    const checkBare = (flags & PROSE_DOT_ALPHA) !== 0;
    if (!checkForeign) return checkBare ? siblingText(text, key) : [text];
    if (!checkBare) return withForeignFiles(text, key, plainText);
  }
  return withForeignFiles(text, key, siblingText);
}

function plainText(text: string): ReactNode[] {
  return [text];
}

function siblingText(text: string, key: string): ReactNode[] {
  const names = bareFileNames(text);
  if (!names.length) return [text];
  const out: ReactNode[] = [];
  let at = 0;
  for (let index = 0; index < names.length; index += 1) {
    const name = names[index]!;
    if (name.start > at) out.push(text.slice(at, name.start));
    out.push(<SiblingFileChip key={`${key}-${index}`} name={name.name} />);
    at = name.end;
  }
  if (at < text.length) out.push(text.slice(at));
  return out;
}
