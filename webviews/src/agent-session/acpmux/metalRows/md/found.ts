// What a finished read or a file search found, as its card lists it (conversation/FileResultCard.tsx): the read's lines, or
// each file with its matching lines.
import { pathOpens } from "../../chips/pathLook";
import { isDeniedPath, pathName } from "../../chips/paths";
import { readRange } from "../../conversation/fileCardWords";
import type { ReadPeek, SearchFile } from "../../conversation/fileResults";
import { fileIcon, hostPath, isAway } from "./chips";
import type { MetalBlock } from "./schema";
import type { At } from "./spans";

export type FoundPart = { type: "peek"; read: ReadPeek } | { type: "hits"; file: SearchFile };

export function readFound(part: FoundPart, at: At): MetalBlock {
  if (part.type === "peek") {
    const { path, start, code } = part.read;
    const range = readRange(at.reading.env.t, part.read);
    return {
      b: "peek",
      icon: fileIcon(path, at),
      t: pathName(path),
      path,
      ...opens(path, at),
      range,
      from: start,
      code,
    };
  }
  const { path, shown, open, count, matches } = part.file;
  return {
    b: "hits",
    icon: fileIcon(path, at),
    t: shown,
    path: open,
    ...opens(open, at),
    ...(count !== undefined && { count }),
    lines: matches.map(({ line, text }) => (line === undefined ? { t: text } : { n: line, t: text })),
  };
}

/** As `FileButton`: no button before the host answered that it opens the file. */
function opens(path: string, at: At): { opens?: true } {
  if (isAway(at) || isDeniedPath(path)) return {};
  const { info, policy } = hostPath(path, at);
  return pathOpens(info, policy) ? { opens: true } : {};
}
