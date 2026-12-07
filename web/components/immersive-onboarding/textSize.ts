export type TextSizeStep = "smaller" | "default" | "large" | "larger" | "largest";

const OFFSETS: ReadonlyArray<readonly [TextSizeStep, number | null]> = [
  ["smaller", -1],
  ["default", null],
  ["large", 1],
  ["larger", 2],
  ["largest", 4],
];

export const TEXT_SIZE_RANGE = { min: 10, max: 20 } as const;

export const PICKER_DENSITIES = ["compact", "cozy", "comfortable"] as const;
export type PickerDensity = (typeof PICKER_DENSITIES)[number];

export const ALL_PICKER_DENSITIES = [
  "ultraCompact",
  "compact",
  "cozy",
  "comfortable",
  "spacious",
] as const;
export type AllPickerDensity = (typeof ALL_PICKER_DENSITIES)[number];

export const DENSITY_BODY_POINTS: Readonly<Record<string, number>> = {
  ultraCompact: 11.2,
  compact: 12.6,
  cozy: 14,
  comfortable: 15.4,
  spacious: 16.8,
};

export type TextSizeChoice = { step: TextSizeStep; points: number | null };

export function textSizeChoices(body: number): TextSizeChoice[] {
  return OFFSETS.map(([step, offset]) => ({
    step,
    points:
      offset === null
        ? null
        : Math.min(TEXT_SIZE_RANGE.max, Math.max(TEXT_SIZE_RANGE.min, Math.round(body + offset))),
  }));
}

export function checkedStep(value: unknown, body: number): TextSizeStep | null {
  if (typeof value !== "number") return "default";
  return textSizeChoices(body).find((choice) => choice.points === value)?.step ?? null;
}

export function samplePoints(choice: TextSizeChoice, body: number): number {
  return choice.points ?? body;
}
