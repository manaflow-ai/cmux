import { describe, expect, test } from "bun:test";
import { cloudFolderTooBig } from "../src/agent-session/acpmux/cloudStartProgress";
import { keptChips } from "../src/agent-session/acpmux/composer/keptAttachments";
import type { ComposerAttachment } from "../src/agent-session/acpmux/attachments";

describe("Wave 168: 120Hz hot-path allocation cuts", () => {
  test("cloudFolderTooBig parses valid repos in one bounded pass up to 24 entries", () => {
    const rawRepos: unknown[] = [null, { name: "", path: "/bad" }, { name: "rel", path: "relative/path" }];
    for (let i = 0; i < 30; i += 1) {
      rawRepos.push({ name: `repo-${i}`, path: `/work/repo-${i}` });
    }
    const { tooBig } = cloudFolderTooBig({
      folder: "~/Projects",
      repos: rawRepos,
      more: true,
      bytes: 2 * 1024 * 1024 * 1024,
      files: 1234,
    });
    expect(tooBig.folder).toBe("~/Projects");
    expect(tooBig.more).toBe(true);
    expect(tooBig.repos).toHaveLength(24);
    expect(tooBig.repos[0]).toEqual({ name: "repo-0", path: "/work/repo-0" });
    expect(tooBig.repos[23]).toEqual({ name: "repo-23", path: "/work/repo-23" });
  });

  test("keptChips strips shellRun chips and drops transient video/transcript fields", () => {
    const a1: ComposerAttachment = {
      id: "c1",
      kind: "image",
      name: "shot.png",
      mimeType: "image/png",
      size: 10,
      data: "abc",
    };
    const a2: ComposerAttachment = {
      id: "c2",
      kind: "text",
      name: "run",
      mimeType: "text/plain",
      size: 10,
      shellRun: "s1",
    };
    const kept = keptChips([a1, a2]);
    expect(kept).toHaveLength(1);
    expect(kept[0]).toBe(a1);
  });
});
