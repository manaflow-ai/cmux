import type { MachineSize } from "@cloud-ts/protocol";

// Config parsing shared by every runtime's entry (Bun main.ts, the edge object).

/** "sm:1,md:2" -> { sm: 1, md: 2 }. */
export function parsePool(s: string): Partial<Record<MachineSize, number>> {
  const out: Partial<Record<MachineSize, number>> = {};
  for (const p of s.split(",").filter(Boolean)) {
    const [k, n] = p.split(":");
    out[k as MachineSize] = Number(n ?? 1);
  }
  return out;
}
