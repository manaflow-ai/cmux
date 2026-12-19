import { expect, test } from "bun:test";
import { rewriteMediaQuery, type MediaOverrides } from "./media";

const dark: MediaOverrides = {
  "prefers-color-scheme": "dark",
  "prefers-reduced-motion": "reduce",
  "prefers-contrast": "more",
};
const light: MediaOverrides = {
  "prefers-color-scheme": "light",
  "prefers-reduced-motion": "no-preference",
  "prefers-contrast": "no-preference",
};
const yes = "(min-width: 0px)";
const no = "(min-resolution: 999999dppx)";

test("media query emulation treats feature names and values case-insensitively", () => {
  for (const query of [
    "(prefers-color-scheme: dark)",
    "(PREFERS-COLOR-SCHEME: DARK)",
    "(Prefers-Color-Scheme : DaRk )",
  ]) {
    expect(rewriteMediaQuery(query, dark)).toBe(yes);
    expect(rewriteMediaQuery(query, light)).toBe(no);
  }
  expect(rewriteMediaQuery("(PREFERS-REDUCED-MOTION: ReDuCe)", dark)).toBe(yes);
  expect(rewriteMediaQuery("(PREFERS-REDUCED-MOTION: ReDuCe)", light)).toBe(no);
  expect(rewriteMediaQuery("(Prefers-Contrast: MORE)", dark)).toBe(yes);
  expect(rewriteMediaQuery("(Prefers-Contrast: MORE)", light)).toBe(no);
});

test("mixed-case emulated features preserve other conditions and boolean tests", () => {
  const query = "screen and (min-width: 400px) and (PREFERS-REDUCED-MOTION), (Prefers-Contrast: MORE)";
  expect(rewriteMediaQuery(query, dark)).toBe(`screen and (min-width: 400px) and ${yes}, ${yes}`);
  expect(rewriteMediaQuery(query, light)).toBe(`screen and (min-width: 400px) and ${no}, ${no}`);
  expect(rewriteMediaQuery("(hover: hover) and (orientation: landscape)", dark)).toBe(
    "(hover: hover) and (orientation: landscape)",
  );
});
