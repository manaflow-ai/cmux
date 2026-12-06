// The guard that keeps the two chat panes on one rule for web video (Lawrence, 2026-12-04, "can we handle
// videos better"): the agent pane's page must say exactly what schemas/web-media/policy.json says, the file the
// Swift side (CmuxEgress WebMedia: the agent pane's host and the native Chief pane) is tested against too
// (WebMediaPolicyTests). A change to either side alone fails one of the two tests.
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { importWithDom } from "./support/importWithDom";

const { AUDIO_EXTENSIONS, VIDEO_EXTENSIONS } = await importWithDom(() => import("../src/agent-session/acpmux/chips/mediaKind"));
const { isRemoteMedia, loadsMediaWithoutClick, mediaKind } = await importWithDom(
  () => import("../src/agent-session/acpmux/chips/replyMediaModel"),
);

type Case = { src: string; kind: "video" | "audio" | null; clickFree: boolean };
type Policy = { videoExtensions: string[]; audioExtensions: string[]; clickFreeSources: string[]; cases: Case[] };

const policy = JSON.parse(readFileSync(join(import.meta.dir, "../../schemas/web-media/policy.json"), "utf8")) as Policy;
// The page gets its click-free prefixes from the host (link.inspect's policy), which sends WebMedia.clickFreeSources.
const hostPolicy = {
  outsideRoots: "confirm" as const,
  remoteImages: "click" as const,
  clickFreeImageHosts: [],
  clickFreeMediaSources: policy.clickFreeSources,
};

describe("web media: the page follows schemas/web-media/policy.json", () => {
  test("the same extensions", () => {
    expect([...VIDEO_EXTENSIONS]).toEqual(policy.videoExtensions);
    expect([...AUDIO_EXTENSIONS]).toEqual(policy.audioExtensions);
  });

  test("every case is web media, and of the kind, the file says", () => {
    expect(policy.cases.length).toBeGreaterThanOrEqual(10);
    for (const c of policy.cases) {
      expect({ src: c.src, media: isRemoteMedia(c.src) }).toEqual({ src: c.src, media: c.kind !== null });
      if (c.kind === "audio") expect({ src: c.src, kind: mediaKind(new URL(c.src).pathname) }).toEqual({ src: c.src, kind: "audio" });
    }
  });

  test("every case loads with no click only when the file says", () => {
    for (const c of policy.cases) {
      expect({ src: c.src, clickFree: loadsMediaWithoutClick(c.src, hostPolicy) }).toEqual({ src: c.src, clickFree: c.clickFree });
    }
  });
});
