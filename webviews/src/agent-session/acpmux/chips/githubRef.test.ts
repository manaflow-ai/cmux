// A pull request or issue address is a reference chip, as Claude desktop draws them (Leo
// 2026-10-19). LinkChips.tsx names the reference and takes the item's own title, for its hover card,
// from the page title cmux has for it.
import { expect, test } from "bun:test";
import { githubPageTitle, githubRefLabel, githubRefTitle } from "./linkChipsModel";

test("a pull request or issue address names its reference", () => {
  expect(githubRefLabel("https://github.com/manaflow-ai/cmux/pull/21738")).toBe("manaflow-ai/cmux#21738");
  expect(githubRefLabel("https://github.com/manaflow-ai/cmux/issues/13742#issuecomment-1")).toBe(
    "manaflow-ai/cmux#13742",
  );
  expect(githubRefLabel("https://github.com/manaflow-ai/cmux/pull/21738/files")).toBeUndefined();
  expect(githubRefLabel("https://github.com/manaflow-ai/cmux")).toBeUndefined();
  expect(githubRefLabel("https://example.com/a/b/pull/1")).toBeUndefined();
});

test("the card's title is the item's own, never GitHub's page furniture", () => {
  expect(
    githubRefTitle("Agent chat: links are blue by teamleaderleo · Pull Request #22350 · manaflow-ai/cmux · GitHub"),
  ).toBe("Agent chat: links are blue");
  expect(githubRefTitle("Links barely stand out · Issue #13742 · manaflow-ai/cmux")).toBe("Links barely stand out");
  expect(githubRefTitle("GitHub")).toBeUndefined();
  expect(githubRefTitle(undefined)).toBeUndefined();
});

test("a GitHub page that is no pull request or issue is titled by what it is", () => {
  const t = githubPageTitle;
  expect(t("https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/47442234064")).toBe(
    "manaflow-ai/cmuxterm-hq · Actions #47442234064",
  );
  expect(t("https://github.com/manaflow-ai/cmux/actions/runs/25653/job/9?pr=1")).toBe(
    "manaflow-ai/cmux · Actions #25653",
  );
  expect(t("https://github.com/manaflow-ai/cmux/actions/workflows/nightly.yml")).toBe(
    "manaflow-ai/cmux · nightly.yml",
  );
  expect(t("https://github.com/manaflow-ai/cmux/commit/28876c6abcdef0123")).toBe("manaflow-ai/cmux@28876c6");
  expect(t("https://github.com/manaflow-ai/cmux/blob/main/webviews/src/a.ts#L10")).toBe(
    "manaflow-ai/cmux · webviews/src/a.ts",
  );
  expect(t("https://github.com/manaflow-ai/cmux/compare/main...lane/x")).toBe("manaflow-ai/cmux · main...lane/x");
  expect(t("https://github.com/manaflow-ai/cmux/releases/tag/v1.2")).toBe("manaflow-ai/cmux · v1.2");
  expect(t("https://github.com/manaflow-ai/cmux/discussions/12")).toBe("manaflow-ai/cmux#12");
  expect(t("https://github.com/manaflow-ai/cmux")).toBe("manaflow-ai/cmux");
  expect(t("https://github.com/manaflow-ai")).toBe("manaflow-ai");
  expect(t("https://github.com/settings/profile")).toBeUndefined();
  expect(t("https://example.com/a/b")).toBeUndefined();
});
