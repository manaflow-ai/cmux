import { describe, expect, test } from "bun:test";
import { accountIdFor } from "../src/agent-session/acpmux/addAccountDialogModel";
import { githubRefTitle } from "../src/agent-session/acpmux/chips/linkChipsModel";
import { cloudV2MoveReason } from "../src/agent-session/acpmux/cloudV2Place";
import {
  ARTIFACT_FRAME_URL,
  SHARED_ARTIFACT_FRAME_URL,
  artifactFrameURL,
  artifactNeedsRun,
} from "../src/agent-session/acpmux/conversation/artifactSandbox";
import { renderFrameURL } from "../src/agent-session/acpmux/conversation/renderCardModel";
import { readLocalGitHubAccount } from "../src/agent-session/acpmux/githubCloudSetup";
import { liftInlineImages } from "../src/agent-session/acpmux/inlineImages";
import { anchoredListEnabled, tanStackVirtualEnabled } from "../src/agent-session/acpmux/list/listFlag";
import { patchName, repositoryFile, repositoryRoot } from "../src/agent-session/acpmux/turnChanges/viewChanges";
import { chordOf } from "../src/pages/editor/devKeys";

function oracleArtifactEndpoint(href: string): string | undefined {
  try {
    const page = new URL(href);
    if (!page.username && !page.password && !page.port) {
      const host = page.hostname.toLowerCase();
      if (page.protocol === "cmux-agent:" && host === "pane") return ARTIFACT_FRAME_URL;
      if (page.protocol === "cmux-page:" && (host === "cmux.agent" || host === "cmux.artifacts"))
        return SHARED_ARTIFACT_FRAME_URL;
    }
  } catch {
    return undefined;
  }
  return undefined;
}

function oracleRenderEndpoint(href: string): string | undefined {
  try {
    const page = new URL(href);
    if (!page.username && !page.password && !page.port) {
      const host = page.hostname.toLowerCase();
      if (page.protocol === "cmux-agent:" && host === "pane") return ARTIFACT_FRAME_URL;
      if (page.protocol === "cmux-page:" && host === "cmux.agent") return SHARED_ARTIFACT_FRAME_URL;
    }
  } catch {
    return undefined;
  }
  return undefined;
}

describe("PR #2bu webviews runtime perf wave", () => {
  test("githubRefTitle slices before separator and strips author suffix", () => {
    expect(githubRefTitle("Fix layout by leo · Pull Request #12 · owner/repo · GitHub")).toBe("Fix layout");
    expect(githubRefTitle("Plain title without separator")).toBe("Plain title without separator");
    expect(githubRefTitle("Pull Request #12 · owner/repo")).toBeUndefined();
    expect(githubRefTitle("GitHub · Build software")).toBeUndefined();
    expect(githubRefTitle(undefined)).toBeUndefined();
  });

  test("accountIdFor handles ASCII fast path, Unicode folding, and collision suffixes", () => {
    expect(accountIdFor("Work Account", "fallback", [])).toBe("work-account");
    expect(accountIdFor("Café Team", "fallback", [])).toBe("cafe-team");
    expect(accountIdFor("cmux", "fallback", [])).toBe("cmux-2");
    expect(accountIdFor("work", "fallback", ["work", "work-2"])).toBe("work-3");
    expect(accountIdFor("!!!", "", [])).toBe("account");
  });

  test("listFlag fast-skips regex when hash lacks =0 and respects disabled flags", () => {
    const prev = Object.getOwnPropertyDescriptor(globalThis, "location");
    try {
      const setHash = (hash: string) =>
        Object.defineProperty(globalThis, "location", { value: { hash }, configurable: true, writable: true });
      setHash("");
      expect(tanStackVirtualEnabled()).toBe(true);
      expect(anchoredListEnabled()).toBe(true);

      setHash("#session=abc");
      expect(tanStackVirtualEnabled()).toBe(true);
      expect(anchoredListEnabled()).toBe(true);

      setHash("#tanstackVirtual=0");
      expect(tanStackVirtualEnabled()).toBe(false);
      expect(anchoredListEnabled()).toBe(true);

      setHash("#foo=1&anchoredList=0&bar=2");
      expect(tanStackVirtualEnabled()).toBe(false);
      expect(anchoredListEnabled()).toBe(false);
    } finally {
      if (prev) Object.defineProperty(globalThis, "location", prev);
      else delete (globalThis as { location?: unknown }).location;
    }
  });

  test("readLocalGitHubAccount strips a single leading @ without regex", () => {
    expect(readLocalGitHubAccount("  @alice ")).toEqual({ user: "alice" });
    expect(readLocalGitHubAccount("@@alice")).toEqual({ user: "@alice" });
    expect(readLocalGitHubAccount({ user: " @bob ", host: " github.com " })).toEqual({
      user: "bob",
      host: "github.com",
    });
    expect(readLocalGitHubAccount("@")).toBeUndefined();
  });

  test("cloudV2MoveReason formats message, capped file list, and trailing punctuation", () => {
    expect(cloudV2MoveReason({ message: "Conflict detected.", files: ["a", "b", "c", "d", "e", "f", "g"] })).toBe(
      "Conflict detected: a, b, c, d, e +2",
    );
    expect(cloudV2MoveReason({ message: "Busy:" })).toBe("Busy");
    expect(cloudV2MoveReason({ files: ["x.ts"] })).toBe("x.ts");
    expect(cloudV2MoveReason({ message: "." })).toBeUndefined();
  });

  test("liftInlineImages handles both clean and whitespace-wrapped base64 payloads", () => {
    const clean = liftInlineImages("Hi ![pic](data:image/png;base64,AAAA)");
    expect(clean.attachments).toHaveLength(1);
    expect(clean.attachments[0]!.data).toBe("AAAA");

    const spaced = liftInlineImages("Hi ![pic](data:image/png;base64,AA AA\nBB)");
    expect(spaced.attachments).toHaveLength(1);
    expect(spaced.attachments[0]!.data).toBe("AAAABB");
  });

  test("viewChanges normalizes paths, trailing slashes, and parent traversals", async () => {
    expect(await repositoryRoot("/repo", async () => ({ root: "/repo///" }))).toBe("/repo");
    expect(await repositoryRoot("/", async () => ({ root: "///" }))).toBe("/");
    expect(repositoryFile("src/a/../b.ts", "/repo/", "/repo/sub/")).toBe("sub/src/b.ts");
    expect(repositoryFile("/tmp/app/x.ts", "/private/tmp/app", "/tmp/app")).toBe("x.ts");
    expect(repositoryFile("~/secret", "/repo", "/repo")).toBeUndefined();
    expect(patchName("/repo/src/a.ts", "/repo///")).toBe("src/a.ts");
  });

  test("artifactFrameURL and renderFrameURL match new URL() oracle across canonical and adversarial origins", () => {
    const prev = Object.getOwnPropertyDescriptor(globalThis, "location");
    const cases = [
      "cmux-agent://pane/",
      "cmux-agent://pane/index.html?x=1#top",
      "cmux-agent://pane",
      "cmux-agent://pane?a=1",
      "cmux-agent://pane#frag",
      "cmux-agent://pane@evil.com/",
      "cmux-agent://pane:8080/",
      "cmux-agent://pane.evil/",
      "cmux-page://cmux.agent/",
      "cmux-page://cmux.agent/chat",
      "cmux-page://cmux.artifacts/",
      "cmux-page://cmux.artifacts:443/",
      "CMUX-AGENT://PANE/",
      "https://example.com/",
      "not-a-url",
    ];
    try {
      for (const href of cases) {
        Object.defineProperty(globalThis, "location", { value: { href }, configurable: true, writable: true });
        expect(artifactFrameURL()).toBe(oracleArtifactEndpoint(href));
        expect(renderFrameURL()).toBe(oracleRenderEndpoint(href));
      }
    } finally {
      if (prev) Object.defineProperty(globalThis, "location", prev);
      else delete (globalThis as { location?: unknown }).location;
    }

    expect(artifactNeedsRun("<p>Hello world</p>")).toBe(false);
    expect(artifactNeedsRun('<a href="&#x6a;avascript:alert(1)">click</a>')).toBe(true);
    expect(artifactNeedsRun('<a href="java\tscript:alert(1)">click</a>')).toBe(true);
  });

  test("devKeys chordOf computes chords without regex or object allocation", () => {
    expect(chordOf({ ctrlKey: false, altKey: false, shiftKey: false, metaKey: true, key: "s", code: "KeyS" })).toBe(
      "cmd+s",
    );
    expect(chordOf({ ctrlKey: true, altKey: true, shiftKey: true, metaKey: true, key: "0", code: "Digit0" })).toBe(
      "ctrl+alt+shift+cmd+0",
    );
    expect(
      chordOf({ ctrlKey: false, altKey: false, shiftKey: false, metaKey: true, key: "[", code: "BracketLeft" }),
    ).toBe("cmd+[");
    expect(
      chordOf({ ctrlKey: false, altKey: false, shiftKey: false, metaKey: false, key: "Escape", code: "Escape" }),
    ).toBe("escape");
  });
});
