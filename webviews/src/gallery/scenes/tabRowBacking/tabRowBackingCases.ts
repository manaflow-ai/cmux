// l10n-allow-file: gallery stress fixture data for the native tab row, not shipped UI.
export type Backdrop = "busy" | "picture";
export type Theme = {
  name: string;
  surface: string;
  label: string;
  selected: string;
};
export type Case = {
  tint: number;
  alpha: number;
  before: [number, number];
  after: [number, number];
};

/** The solver's numbers (cargo test row_backing_stress_numbers): worst of a black and a white desktop. */
export const THEMES: { theme: Theme; cases: Case[] }[] = [
  {
    theme: {
      name: "One Dark",
      surface: "#282C34",
      label: "#9DA5B4",
      selected: "#FFFFFF",
    },
    cases: [
      { tint: 0.3, alpha: 0.76, before: [1.37, 1.83], after: [3.1, 8.1] },
      { tint: 0.6, alpha: 0.57, before: [1.53, 3.94], after: [3.1, 8.1] },
    ],
  },
  {
    theme: {
      name: "Light",
      surface: "#FFFFFF",
      label: "#5C5C5C",
      selected: "#1F1F1F",
    },
    cases: [
      { tint: 0.3, alpha: 0.57, before: [1.29, 1.93], after: [3.07, 7.82] },
      { tint: 0.6, alpha: 0.25, before: [2.28, 5.79], after: [3.07, 7.82] },
    ],
  },
  {
    theme: {
      name: "Dark",
      surface: "#1E1E1E",
      label: "#9D9D9D",
      selected: "#D4D4D4",
    },
    cases: [
      { tint: 0.3, alpha: 0.71, before: [1.43, 1.29], after: [3.08, 5.89] },
      { tint: 0.6, alpha: 0.5, before: [1.59, 2.98], after: [3.08, 5.89] },
    ],
  },
];
