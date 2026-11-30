import { describe, expect, it } from "vitest";
import { installProgress } from "./installRetry";

const t = ((key: string) => key) as Parameters<typeof installProgress>[1];

describe("installProgress", () => {
  it("keeps package-manager warnings out of an installing row", () => {
    // Leo's screenshot: the Gemini CLI row read "npm warn deprecated @github/keytar@7.10.6: ...".
    expect(installProgress("npm warn deprecated @github/keytar@7.10.6: Package no longer supported.", t)).toBe(
      "harnesses.installing",
    );
    expect(installProgress("npm notice New major version of npm available!", t)).toBe("harnesses.installing");
    expect(installProgress(" WARN  deprecated glob@7.2.3", t)).toBe("harnesses.installing");
    expect(installProgress("   ", t)).toBe("harnesses.installing");
  });

  it("shows a real progress line as is", () => {
    expect(installProgress("added 412 packages in 9s", t)).toBe("added 412 packages in 9s");
    expect(installProgress("Downloading agy 1.4.2...", t)).toBe("Downloading agy 1.4.2...");
  });
});
