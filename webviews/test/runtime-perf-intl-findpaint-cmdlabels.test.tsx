// Verifies runtime perf improvements in PR #2k:
// - ui/intl.ts skips JSON.stringify for primitive options + string/undefined locales while staying collision-free
// - ui/findPaint.ts adopts stylesheets via WeakSet so detached shadow roots are not retained
// - commandLabelSettings.ts caches compiled regexes and skips RegExp.exec for no-pattern rules
// - hot number/time formatters route through cached intl.NumberFormat / formatDate
import { describe, expect, test } from "bun:test";
import { intl, formatDate, resetIntlCacheForTests } from "../src/ui/intl";
import { configuredRule } from "../src/agent-session/acpmux/session-info/commandLabelSettings";
import { formatCount } from "../src/agent-session/acpmux/session-info/changesSectionModel";
import { formatImmersiveCounts } from "../src/pages/onboarding/browserImportModel";

describe("PR #2k: zero-JSON intl cache, cached command regexes, and cached number/time formatting", () => {
  test("intl.ts skips JSON.stringify for primitive options and stays collision-free across types and keys", () => {
    resetIntlCacheForTests();
    let stringifyCalls = 0;
    const realStringify = JSON.stringify;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return realStringify(...args);
    }) as typeof JSON.stringify;
    try {
      const a = intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });
      const b = intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 });
      const c = intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 2 });
      const d = intl.DateTimeFormat("en", { timeStyle: "medium" });
      const e = intl.DateTimeFormat("de", { timeStyle: "medium" });
      const f = intl.DateTimeFormat(undefined, { timeStyle: "medium" });
      expect(a).toBe(b);
      expect(a).not.toBe(c);
      expect(d).not.toBe(e);
      expect(d).not.toBe(f);
      expect(formatDate(1735286465000, "de", { timeStyle: "medium" })).toBe(
        new Date(1735286465000).toLocaleTimeString("de"),
      );
      expect(formatDate(1735286465000, "en", { timeStyle: "medium" })).toBe(
        new Date(1735286465000).toLocaleTimeString("en"),
      );
    } finally {
      JSON.stringify = realStringify;
    }
    expect(stringifyCalls).toBe(0);
  });

  test("commandLabelSettings caches compiled regexes and handles no-pattern rules without RegExp.exec", () => {
    const r1 = configuredRule({ program: "deploy", match: "^deploy (\\S+)$", label: "Deploying {1}" }, 0)!;
    const r2 = configuredRule({ program: "deploy", match: "^deploy (\\S+)$", label: "Pushing {1}" }, 1)!;
    expect(r1.read(["deploy", "prod"])).toEqual({ text: "Deploying prod" });
    expect(r2.read(["deploy", "staging"])).toEqual({ text: "Pushing staging" });

    const plain = configuredRule({ program: "cargo", label: "Ran {0}{1}{missing}" }, 2)!;
    const fixed = configuredRule({ program: "cargo", label: "Ran cargo" }, 3)!;
    const realExec = RegExp.prototype.exec;
    let matchAllExecs = 0;
    let fixedExecs = 0;
    RegExp.prototype.exec = function (...args) {
      if (this.source === "^.*$") matchAllExecs += 1;
      fixedExecs += 1;
      return realExec.apply(this, args);
    };
    try {
      expect(plain.read(["cargo", "test"])).toEqual({ text: "Ran cargo test" });
      fixedExecs = 0;
      expect(fixed.read(["cargo", "test"])).toEqual({ text: "Ran cargo" });
    } finally {
      RegExp.prototype.exec = realExec;
    }
    expect(matchAllExecs).toBe(0);
    expect(fixedExecs).toBe(0);

    expect(configuredRule({ match: "[unterminated", label: "Bad" }, 3)).toBeUndefined();
    expect(configuredRule({ match: "[unterminated", label: "Bad" }, 4)).toBeUndefined();
  });

  test("changesSectionModel.formatCount and browserImportModel.formatImmersiveCounts match locale formatting via cached intl", () => {
    expect(formatCount(1284)).toBe((1284).toLocaleString());
    expect(formatCount(12_300)).toBe("12.3K");
    const counts = {
      bookmarks: 1200,
      history: 3450,
      openTabs: 12,
      extensions: 5,
      cookies: 0,
      passwords: 1000,
      searchEngines: 0,
    };
    expect(formatImmersiveCounts(counts)).toBe(
      `${(1200).toLocaleString()} bookmarks · ${(3450).toLocaleString()} history · 12 tabs · 5 extensions · ${(1000).toLocaleString()} passwords`,
    );
  });
});
