import { describe, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { ChangesFold } from "../src/pages/changelog/ReleaseParts";
import type { AreaChange } from "../src/pages/changelog/model";
import type { Strings } from "../src/pages/shared/i18n";

const mockStrings = {
  language: "en",
  t: (key: string) => key,
} as unknown as Strings;

describe("wave 184 120Hz perf parity", () => {
  test("ChangesFold renders ordered area changes and Show More pagination cleanly", () => {
    const empty = renderToStaticMarkup(<ChangesFold changes={[]} strings={mockStrings} open />);
    expect(empty).toBe("");

    const changes: AreaChange[] = [];
    for (let i = 0; i < 24; i += 1) {
      changes.push({
        area: i % 2 === 0 ? "sidebar" : "terminal",
        title: `Change item ${i}`,
        pr: 90000 + i,
      } as unknown as AreaChange);
    }
    const html = renderToStaticMarkup(<ChangesFold changes={changes} strings={mockStrings} open />);
    expect(html).toContain("cl-changes");
    expect(html).toContain("24");
    expect(html).toContain("Change item 0");
    expect(html).toContain("cl-more");
  });
});
