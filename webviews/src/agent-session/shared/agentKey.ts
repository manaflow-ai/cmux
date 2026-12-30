/// The agent a harness id names: its first word, lowercased. acpmux names harnesses
/// by config id, so variants share their agent ("claude-sr" is "claude").
const WORD_SEP_RE = /[-_\s]+/;

function isAsciiWordSep(code: number): boolean {
  return code === 45 || code === 95 || code === 32 || (code >= 9 && code <= 13);
}

export function agentKey(id: string | undefined): string | undefined {
  if (!id) return undefined;
  const len = id.length;
  let i = 0;
  while (i < len) {
    const code = id.charCodeAt(i);
    if (code >= 128) {
      const word = id.split(WORD_SEP_RE).find(Boolean);
      return word ? word.toLowerCase() : undefined;
    }
    if (!isAsciiWordSep(code)) break;
    i += 1;
  }
  if (i >= len) return undefined;
  const start = i;
  let hasUpper = false;
  while (i < len) {
    const code = id.charCodeAt(i);
    if (code >= 128) {
      const word = id.split(WORD_SEP_RE).find(Boolean);
      return word ? word.toLowerCase() : undefined;
    }
    if (isAsciiWordSep(code)) break;
    if (code >= 65 && code <= 90) hasUpper = true;
    i += 1;
  }
  const word = start === 0 && i === len ? id : id.slice(start, i);
  return hasUpper ? word.toLowerCase() : word;
}
