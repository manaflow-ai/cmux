import { describe, expect, test } from "bun:test";
import { gitHubReference, referenceNodes } from "../src/githubReferences";

describe("agent chat GitHub references", () => {
  test("resolves fleet short repository aliases", () => {
    expect(gitHubReference("hq#59438", "manaflow-ai/cmux")).toMatchObject({
      repositorySlug: "manaflow-ai/cmuxterm-hq",
      url: "https://github.com/manaflow-ai/cmuxterm-hq/issues/59438",
    });
    expect(gitHubReference("infra#9338", "manaflow-ai/cmux")).toMatchObject({
      repositorySlug: "manaflow-ai/cmux-infra",
      url: "https://github.com/manaflow-ai/cmux-infra/issues/9338",
    });
  });

  test("keeps unknown short names and unresolved bare references as text", () => {
    expect(gitHubReference("unknown#12", "manaflow-ai/cmux")).toBeNull();
    expect(referenceNodes("unknown#12", "manaflow-ai/cmux")).toBeNull();
    expect(gitHubReference("#85273", "manaflow-ai/cmux")).toMatchObject({
      repositorySlug: "manaflow-ai/cmux",
      url: "https://github.com/manaflow-ai/cmux/issues/85273",
    });
    expect(gitHubReference("#85273", null)).toBeNull();
  });
});
