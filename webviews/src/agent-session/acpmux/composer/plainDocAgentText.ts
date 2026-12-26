import type { Node as ProseNode } from "@milkdown/kit/prose/model";

/** Fast path for `agentText` when the live ProseMirror document holds only unmarked plain
 *  paragraphs (and optional non-trailing hardbreaks) with no leading spaces or spaces adjacent
 *  to hardbreaks, avoiding a full remark parse + runSync + stringify on every keystroke. */
export function plainDocAgentText(doc: ProseNode): string | undefined {
  if (doc.childCount === 0) return "";
  let result = "";
  for (let i = 0; i < doc.childCount; i += 1) {
    const block = doc.child(i);
    if (block.type.name !== "paragraph" || block.content.size === 0) return undefined;
    let out = "";
    for (let j = 0; j < block.childCount; j += 1) {
      const child = block.child(j);
      if (child.isText) {
        if (child.marks.length > 0) return undefined;
        const text = child.text!;
        if (text.includes("\r") || text.includes("\t") || text.includes("\u200b")) return undefined;
        out += text;
      } else if (child.type.name === "hardbreak") {
        if (j === block.childCount - 1) return undefined;
        out += "\n";
      } else {
        return undefined;
      }
    }
    if (out.startsWith(" ") || out.includes(" \n") || out.includes("\n ")) return undefined;
    const trimmed = out.replace(/ +$/, "");
    if (!trimmed) return undefined;
    result += i > 0 ? `\n\n${trimmed}` : trimmed;
  }
  return result;
}
