// Every Cloud machine size, through the composer's Cloud options: the menu's rows under every plan's largest size,
// the pick a start sends, and the words each size shows. The ladder is cmux-platform domain/Sizes.ts MACHINE_SIZES at
// create time (Admission.ts CHAT_SIZE_NAMES: `lgx` is reached only by a resize, so no create names it).
import { expect, test } from "bun:test";
import { CLOUD_SIZES, cloudPlanFromReply, cloudSizeWords, sizeFits, type CloudSize } from "./cloudPlans";
import { allowedSize, cloudSizeRows } from "./cloudOptions/cloudOptionsModel";

const LADDER: Record<CloudSize, { cpu: number; memory: number }> = {
  sm: { cpu: 2, memory: 4 },
  md: { cpu: 4, memory: 8 },
  lg: { cpu: 8, memory: 16 },
  xl: { cpu: 16, memory: 32 },
  "2xl": { cpu: 32, memory: 64 },
};

const words = (cpu: number, memory: number) => `${cpu} vCPU|${memory}`;

test("the composer offers every size a create can name, smallest first, and no other", () => {
  expect([...CLOUD_SIZES]).toEqual(["sm", "md", "lg", "xl", "2xl"]);
});

test("each size's words name its ladder vCPUs and memory", () => {
  const t = (_key: string, values?: Record<string, string>) => words(Number(values?.cpu), Number(values?.memory));
  for (const size of CLOUD_SIZES) {
    expect(cloudSizeWords(size, t as never)).toBe(words(LADDER[size].cpu, LADDER[size].memory));
  }
});

for (const maxSize of CLOUD_SIZES) {
  test(`a plan whose largest is ${maxSize}: sizes up to it are pickable and sent, larger ones locked and never sent`, () => {
    const plan = cloudPlanFromReply({ plan: { state: "active", id: "p", max_size: maxSize } });
    const rows = cloudSizeRows(plan);
    expect(rows.map((row) => row.size)).toEqual([...CLOUD_SIZES]);
    const cap = CLOUD_SIZES.indexOf(maxSize);
    for (const [index, row] of rows.entries()) {
      expect(row.locked).toBe(index > cap);
      expect(sizeFits(row.size, maxSize)).toBe(index <= cap);
      // A pick past the plan (one kept from before a downgrade) goes as none: the host's default, never a refusal.
      expect(allowedSize(row.size, plan)).toBe(index <= cap ? row.size : undefined);
    }
  });
}

test("with no plan known every size is pickable and the server decides", () => {
  const plan = cloudPlanFromReply({});
  for (const row of cloudSizeRows(plan)) expect(row.locked).toBe(false);
  for (const size of CLOUD_SIZES) expect(allowedSize(size, plan)).toBe(size);
});

test("with no plan every size is locked, and none is sent", () => {
  const plan = cloudPlanFromReply({ plan: { state: "none" } });
  for (const row of cloudSizeRows(plan)) expect(row.locked).toBe(true);
});

test("a size no create names (lgx, a typo) is never sent", () => {
  const plan = cloudPlanFromReply({ plan: { state: "active", id: "max", max_size: "2xl" } });
  for (const size of ["lgx", "XL", "", "3xl"]) expect(allowedSize(size, plan)).toBeUndefined();
});
