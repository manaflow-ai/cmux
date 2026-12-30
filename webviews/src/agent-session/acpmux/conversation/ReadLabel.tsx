// A call that read one file draws as one kind of row, whatever made it (readPath.ts): the book icon
// and "Read <file name>", the full path on hover, as the Codex app draws its reads (Lucas, 2026-11-14
// standup: "just have the file here ... if you hover over the file name, it'll show the rest"). A name
// alone keeps the row on one line. A shell-backed read opens to its command and output.
import type { Translate } from "../i18n";
import { leadingVerb } from "./toolVerbModel";
import { ToolLabel } from "./ToolVerb";
import { WithFacts } from "../chips/FactsHoverCard";

/// "Read <file name>" in the reader's language, the name showing its full path on its hover card
/// (chips/FactsHoverCard.tsx: a tooltip only names a control that shows no text).
function readFileName(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return path;
  const slash = path.lastIndexOf("/", end - 1);
  return slash < 0 ? (end === path.length ? path : path.slice(0, end)) : path.slice(slash + 1, end);
}

export function ReadLabel({ path, full, t }: { path: string; full: string; t: Translate }) {
  const name = readFileName(path);
  const label = t("command.read", { file: "\u0000" });
  const slot = label.indexOf("\u0000");
  const before = slot < 0 ? label : label.slice(0, slot);
  const nextSlot = slot < 0 ? -1 : label.indexOf("\u0000", slot + 1);
  const after = slot < 0 ? "" : nextSlot < 0 ? label.slice(slot + 1) : label.slice(slot + 1, nextSlot);
  const file = (
    <WithFacts facts={[{ value: full, code: true }]}>
      {(facts) => (
        <span {...facts} className="cv-tool__file">
          {name}
        </span>
      )}
    </WithFacts>
  );
  return (
    <ToolLabel verb={after ? undefined : leadingVerb(before)} subject={file}>
      {before}
      {file}
      {after}
    </ToolLabel>
  );
}
