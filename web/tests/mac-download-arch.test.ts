import { describe, expect, test } from "bun:test";
import {
  CLASSIC_RELEASE_TAG,
  DOWNLOAD_URL,
  downloadConfirmationHref,
  macDownloadUrl,
  otherMacDownloadArches,
  parseMacDownloadArch,
  parseMacDownloadEdition,
} from "../app/lib/download";
import {
  detectMacArchFromHints,
  detectMacArchFromRenderer,
} from "../app/lib/mac-arch";

describe("macOS architecture download URLs and confirmation params", () => {
  test("resolves direct DMG URLs for arm64, x86_64, and universal on classic and next", () => {
    expect(CLASSIC_RELEASE_TAG).toBe("v0.65.2.2");
    expect(DOWNLOAD_URL).toBe(
      "https://github.com/manaflow-ai/cmux/releases/download/v0.65.2.2/cmux-macos-arm64.dmg",
    );
    expect(macDownloadUrl("arm64", "classic")).toBe(
      "https://github.com/manaflow-ai/cmux/releases/download/v0.65.2.2/cmux-macos-arm64.dmg",
    );
    expect(macDownloadUrl("x86_64", "classic")).toBe(
      "https://github.com/manaflow-ai/cmux/releases/download/v0.65.2.2/cmux-macos-x86_64.dmg",
    );
    expect(macDownloadUrl("universal", "classic")).toBe(
      "https://github.com/manaflow-ai/cmux/releases/download/v0.65.2.2/cmux-macos.dmg",
    );

    // cmux NEXT stable (v2.0.0 and later, release.yml on feat-cmux-next) publishes one
    // universal cmux-macos.dmg and no per-arch DMGs, and the current classic latest has
    // the same file, so every NEXT link must name it or it 404s once v2 is latest.
    for (const arch of ["arm64", "x86_64", "universal"] as const) {
      expect(macDownloadUrl(arch, "next")).toBe(
        "https://github.com/manaflow-ai/cmux/releases/latest/download/cmux-macos.dmg",
      );
    }
  });

  test("builds and parses download confirmation URLs cleanly", () => {
    expect(downloadConfirmationHref()).toBe("/download/confirmation?dl=1");
    expect(downloadConfirmationHref({ arch: "x86_64", edition: "classic" })).toBe(
      "/download/confirmation?dl=1&arch=x86_64",
    );
    expect(downloadConfirmationHref({ arch: "universal", edition: "classic" })).toBe(
      "/download/confirmation?dl=1&arch=universal",
    );
    expect(downloadConfirmationHref({ arch: "arm64", edition: "next" })).toBe(
      "/download/confirmation?dl=1&edition=next",
    );
    expect(downloadConfirmationHref({ arch: "x86_64", edition: "next" })).toBe(
      "/download/confirmation?dl=1&arch=x86_64&edition=next",
    );

    expect(parseMacDownloadArch(null)).toBe("arm64");
    expect(parseMacDownloadArch("invalid")).toBe("arm64");
    expect(parseMacDownloadArch("x86_64")).toBe("x86_64");
    expect(parseMacDownloadArch("universal")).toBe("universal");
    expect(parseMacDownloadEdition(null)).toBe("classic");
    expect(parseMacDownloadEdition("next")).toBe("next");
  });

  test("orders secondary builds as Intel and Universal when arm64 is primary", () => {
    expect(otherMacDownloadArches("arm64")).toEqual(["x86_64", "universal"]);
    expect(otherMacDownloadArches("x86_64")).toEqual(["arm64", "universal"]);
    expect(otherMacDownloadArches("universal")).toEqual(["arm64", "x86_64"]);
  });
});

describe("macOS architecture auto-detection", () => {
  test("detects Apple Silicon and Intel from User-Agent Client Hints on macOS only", () => {
    expect(detectMacArchFromHints({ platform: "macOS", architecture: "arm" })).toBe("arm64");
    expect(detectMacArchFromHints({ platform: "macOS", architecture: "x86" })).toBe("x86_64");
    expect(detectMacArchFromHints({ platform: "Windows", architecture: "x86" })).toBeNull();
    expect(detectMacArchFromHints({ platform: "macOS", architecture: "" })).toBeNull();
    expect(detectMacArchFromHints(undefined)).toBeNull();
  });

  test("detects Apple Silicon and Intel from WebGL renderer strings on macOS only", () => {
    expect(detectMacArchFromRenderer("ANGLE (Apple, Apple M3 Pro, OpenGL 4.1)", true)).toBe("arm64");
    expect(detectMacArchFromRenderer("Apple GPU", true)).toBe("arm64");
    expect(detectMacArchFromRenderer("ANGLE (Intel Inc., Intel(R) Iris(TM) Plus Graphics 640, OpenGL 4.1)", true)).toBe("x86_64");
    expect(detectMacArchFromRenderer("AMD Radeon Pro 5500M OpenGL Engine", true)).toBe("x86_64");
    expect(detectMacArchFromRenderer("Google SwiftShader", true)).toBeNull();
    expect(detectMacArchFromRenderer("Intel(R) UHD Graphics 630", false)).toBeNull();
  });
});
