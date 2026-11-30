// What one streamed chunk costs in `referenceScopes` (whose repository a bare #N links to) while a
// reply streams under a running command, the case that changes the transcript's last two rows on
// every chunk. Prints the time per chunk and how many chunks handed the rows a new scope object
// (a new one re-renders every row in view). It must not grow with the chat: 6,000 rows read
// 3.1 ms a chunk and 300 new scopes of 300 before the kept reading ended above both rows, 0.05 ms
// and 1 after.
//   bun bench/reference-scopes.bench.ts [ROWS=6000] [WEBVIEWS_DIR=.]   (a second tree for a before/after)
const [rowsArg, dir = `${import.meta.dir}/..`] = process.argv.slice(2);
const { newReferenceScopeCache, referenceScopes } = await import(
  `${dir}/src/agent-session/acpmux/conversation/bareReferences.ts`
);
const ROWS = Number(rowsArg ?? 6000);
let id = 0;
const user = (text: string) => ({ kind: "user", id: `r${id++}`, text });
const assistant = (text: string) => ({ kind: "assistant", id: `r${id++}`, text });
const history: any[] = [];
for (let t = 0; history.length < ROWS; t++)
  history.push(
    user(`turn ${t}: look at https://github.com/manaflow-ai/cmux/pull/${t + 1}`),
    assistant(`Done with #${t + 1}. ${"word ".repeat(40)}`),
  );
const prompt = user("go on");
const toolId = `r${id++}`,
  replyId = `r${id++}`;
const chunk = (n: number) => [
  ...history,
  prompt,
  { kind: "assistant", id: toolId, text: `line ${n}` },
  { kind: "assistant", id: replyId, text: `chunk ${n} ` + "w ".repeat(n % 50) },
];
const cache = newReferenceScopeCache();
const snaps = Array.from({ length: 400 }, (_, n) => chunk(n));
for (let n = 0; n < 100; n++) referenceScopes(snaps[n], cache);
const t0 = performance.now();
let news = 0,
  prev: unknown;
for (let n = 100; n < 400; n++) {
  const scope = referenceScopes(snaps[n], cache)(prompt.id);
  if (scope !== prev) news++;
  prev = scope;
}
console.log(
  JSON.stringify({
    rows: ROWS,
    ms_per_chunk: +((performance.now() - t0) / 300).toFixed(4),
    new_scope_objects_of_300: news,
  }),
);
