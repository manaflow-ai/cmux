// Diffs for tool calls. A tool reports an edit either as old and new text or as a unified
// diff; both become rows the view draws the same way.

export type FileDiff = { path: string; oldText: string; newText: string; rows?: DiffRow[] };
export type DiffRow = { t: "ctx" | "add" | "del" | "hunk"; text: string; a?: number; b?: number };

export function looksLikeDiff(s: string): boolean {
  return /^(diff --git |--- .*\n\+\+\+ |@@ -\d)/m.test(s) && /^@@ /m.test(s);
}

/** Splits a unified diff into files, each with its rows. */
export function parseUnifiedDiff(text: string): FileDiff[] {
  const files: FileDiff[] = [];
  let cur = null as FileDiff | null;
  let a = 0;
  let b = 0;
  const start = (path: string) => {
    cur = { path, oldText: "", newText: "", rows: [] };
    files.push(cur);
    return cur;
  };
  for (const line of text.split("\n")) {
    if (line.startsWith("diff --git ")) {
      start(line.replace(/^diff --git a\/(.*?) b\/.*$/, "$1"));
    } else if (line.startsWith("+++ ")) {
      const path = line.slice(4).replace(/^b\//, "").trim();
      const c: FileDiff = cur && !cur.rows!.length ? cur : start(path);
      if (path !== "/dev/null") c.path = path;
    } else if (line.startsWith("--- ")) {
      if (!cur || cur.rows!.length) start(line.slice(4).replace(/^a\//, "").trim());
    } else if (line.startsWith("@@")) {
      const m = /^@@ -(\d+)(?:,\d+)? \+(\d+)/.exec(line);
      a = Number(m?.[1] ?? 1);
      b = Number(m?.[2] ?? 1);
      (cur ?? start("")).rows!.push({ t: "hunk", text: line });
    } else if (cur?.rows!.length) {
      const rows = cur.rows!;
      if (line.startsWith("+")) rows.push({ t: "add", text: line.slice(1), b: b++ });
      else if (line.startsWith("-")) rows.push({ t: "del", text: line.slice(1), a: a++ });
      else if (line.startsWith(" ")) rows.push({ t: "ctx", text: line.slice(1), a: a++, b: b++ });
    }
  }
  return files.filter((f) => f.rows!.length);
}

const MAX_CELLS = 4_000_000;

/** Line diff of two texts with `context` unchanged lines kept around each change. */
export function lineDiff(oldText: string, newText: string, context = 3): DiffRow[] {
  const A = oldText ? oldText.split("\n") : [];
  const B = newText ? newText.split("\n") : [];
  let pre = 0;
  while (pre < A.length && pre < B.length && A[pre] === B[pre]) pre++;
  let suf = 0;
  while (suf < A.length - pre && suf < B.length - pre && A[A.length - 1 - suf] === B[B.length - 1 - suf]) suf++;
  const a = A.slice(pre, A.length - suf);
  const b = B.slice(pre, B.length - suf);
  const mid: DiffRow[] = [];
  if (a.length * b.length > MAX_CELLS) {
    // Too large for the table: show it as one replaced block.
    a.forEach((text, i) => mid.push({ t: "del", text, a: pre + i + 1 }));
    b.forEach((text, i) => mid.push({ t: "add", text, b: pre + i + 1 }));
  } else {
    const w = b.length + 1;
    const lcs = new Uint32Array((a.length + 1) * w);
    for (let i = a.length - 1; i >= 0; i--)
      for (let j = b.length - 1; j >= 0; j--) lcs[i * w + j] = a[i] === b[j] ? lcs[(i + 1) * w + j + 1]! + 1 : Math.max(lcs[(i + 1) * w + j]!, lcs[i * w + j + 1]!);
    let i = 0;
    let j = 0;
    while (i < a.length || j < b.length) {
      if (i < a.length && j < b.length && a[i] === b[j]) mid.push({ t: "ctx", text: a[i]!, a: pre + ++i, b: pre + ++j });
      else if (i < a.length && (j >= b.length || lcs[(i + 1) * w + j]! >= lcs[i * w + j + 1]!)) mid.push({ t: "del", text: a[i]!, a: pre + ++i });
      else mid.push({ t: "add", text: b[j]!, b: pre + ++j });
    }
  }
  const all: DiffRow[] = [
    ...A.slice(0, pre).map((text, i) => ({ t: "ctx" as const, text, a: i + 1, b: i + 1 })),
    ...mid,
    ...A.slice(A.length - suf).map((text, i) => ({ t: "ctx" as const, text, a: A.length - suf + i + 1, b: B.length - suf + i + 1 })),
  ];
  // Keep only the lines near a change.
  const keep = new Uint8Array(all.length);
  all.forEach((r, i) => {
    if (r.t === "ctx") return;
    for (let k = Math.max(0, i - context); k <= Math.min(all.length - 1, i + context); k++) keep[k] = 1;
  });
  const out: DiffRow[] = [];
  let gap = true;
  all.forEach((r, i) => {
    if (!keep[i]) return void (gap = true);
    if (gap && out.length) out.push({ t: "hunk", text: "" });
    gap = false;
    out.push(r);
  });
  return out;
}

export function rowsOf(d: FileDiff): DiffRow[] {
  return d.rows ?? lineDiff(d.oldText, d.newText);
}

export function diffStat(rows: DiffRow[]): { add: number; del: number } {
  let add = 0;
  let del = 0;
  for (const r of rows) {
    if (r.t === "add") add++;
    else if (r.t === "del") del++;
  }
  return { add, del };
}
