import { test } from "bun:test";
import { layoutConversation, type AcpmuxRow, type RowHeights } from "../src/agent-session/acpmux/model";
test("probe", () => {
  const stacks = new Map<string, number>();
  const row = (id: string, kind: string): AcpmuxRow => ({ id, version: 1, at: 0, kind });
  const hidden = Array.from({ length: 64 }, (_, i): AcpmuxRow => ({
    ...row(`h${i}`, "user"),
    get incoming(): AcpmuxRow["incoming"] {
      const s = (new Error().stack ?? "").split("\n").slice(2, 4).map((l) => l.trim().replace(/\(.*\/src\//, "(")).join(" <- ");
      stacks.set(s, (stacks.get(s) ?? 0) + 1);
      return { kind: "hidden" };
    },
  }));
  const rows = [{ ...row("answer", "assistant"), text: "Done." }, ...hidden, row("footer", "turnSummary")];
  layoutConversation(rows, 720, undefined, undefined, new WeakMap());
  for (const [s, n] of [...stacks].sort((a, b) => b[1] - a[1])) console.log(n, s);
});
