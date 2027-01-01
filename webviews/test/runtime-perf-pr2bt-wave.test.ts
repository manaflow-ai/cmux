import { describe, expect, test } from "bun:test";
import {
  githubConnectCall,
  GITHUB_CONNECT_CLI,
  isGitHubOwner,
} from "../src/agent-session/acpmux/conversation/githubConnect";
import { recapPoints } from "../src/agent-session/acpmux/conversation/recapPoints";
import { verbsCss } from "../src/agent-session/acpmux/conversation/toolVerbModel";
import { renderIconSvg } from "../src/agent-session/acpmux/icons/IconSvg";
import { FIND_ACTIVE_HIGHLIGHT } from "../src/agent-session/acpmux/conversation/chatFind";
import { findActiveRange } from "../src/agent-session/acpmux/transcript/findReveal";
import { annotateDiffMetadata } from "../src/diff-metadata";
import { remoteImageURL, resolveImageURL } from "../src/pages/markdown/host";
import { contactHandle } from "../src/pages/settings/chiefContact";
import { accountSignInURL } from "../src/pages/shared/signIn/accountSignIn";

function oracleGitHubSignInURL(raw: unknown): string | undefined {
  if (typeof raw !== "string") return undefined;
  try {
    const url = new URL(raw);
    if (url.protocol !== "https:" || url.username || url.password || url.port) return undefined;
    return url.hostname.toLowerCase() === "github.com" ? url.toString() : undefined;
  } catch {
    return undefined;
  }
}

function oracleRemoteImageURL(src: string, base: string): string {
  let href: string;
  try {
    href = new URL(src).href;
  } catch {
    return "";
  }
  const bytes = new TextEncoder().encode(href);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return base + btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}

describe("PR #2bt webviews runtime perf wave", () => {
  test("accountSignInURL matches new URL() oracle across canonical and adversarial inputs", () => {
    const cases: unknown[] = [
      "https://github.com/login/device",
      "https://github.com/login/oauth/authorize?client_id=abc&scope=repo+user&state=x-1_2#top",
      "https://github.com",
      "https://github.com/",
      "HTTPS://GITHUB.COM/login/device",
      "https://github.com:443/login/device",
      "https://github.com:8443/login/device",
      "https://user@github.com/login/device",
      "https://user:pass@github.com/login/device",
      "https://github.com/a/./b",
      "https://github.com/a/../b",
      "https://github.com/a/%2e/b",
      "https://github.com/a/%2E%2e/b",
      "https://github.com/login?q='quoted'",
      "https://git\thub.com/login/device",
      "https://%67ithub.com/login/device",
      "http://github.com/login/device",
      "https://example.com/login/device",
      "https://evil-github.com/login",
      "https://github.com.evil.test/login",
      "https://xn--github-cva.com/login",
      "not-a-url",
      "",
      null,
      123,
    ];
    for (const input of cases) {
      expect(accountSignInURL(input)).toBe(oracleGitHubSignInURL(input));
    }
  });

  test("remoteImageURL matches new URL() oracle across canonical, port, IPv4, punycode, and dot-segment URLs", () => {
    const base = "cmux-page://cmux.markdown/remote/";
    const cases = [
      "https://images.example.com/a/b.png?w=800&fmt=webp#top",
      "http://cdn.example.com:8080/img.png",
      "https://cdn.example.com:8443/img.png?v=1",
      "https://cdn.example.com:443/img.png",
      "http://cdn.example.com:80/img.png",
      "https://cdn.example.com:99999/img.png",
      "https://cdn.example.com",
      "https://CDN.Example.COM/Path/Img.png",
      "http://127.0.0.1/a.png",
      "http://0177.0.0.1/a.png",
      "http://2130706433/a.png",
      "https://xn--bcher-kva.example/img.png",
      "https://bücher.example/img.png",
      "https://cdn.example.com/a/./b.png",
      "https://cdn.example.com/a/../b.png",
      "https://cdn.example.com/a/%2e/b.png",
      "https://cdn.example.com/a/%2E%2e/b.png",
      "https://cdn.example.com/img.png?q='quote'",
      "https://user@cdn.example.com/img.png",
      "not-a-valid-url",
    ];
    for (const src of cases) {
      expect(remoteImageURL(src, base)).toBe(oracleRemoteImageURL(src, base));
    }
  });

  test("resolveImageURL handles local single-segment, multi-segment, encoded, query/hash, and blocked URLs", () => {
    const assetBase = "cmux-page://cmux.markdown/asset/";
    const remoteBase = "cmux-page://cmux.markdown/remote/";
    expect(resolveImageURL("diagram.png", assetBase)).toBe(`${assetBase}diagram.png`);
    expect(resolveImageURL("./diagram.png?v=2#fig", assetBase)).toBe(`${assetBase}diagram.png`);
    expect(resolveImageURL("my%20pic.png", assetBase)).toBe(`${assetBase}my%20pic.png`);
    expect(resolveImageURL("assets/sub/pic name.png#top", assetBase)).toBe(`${assetBase}assets/sub/pic%20name.png`);
    expect(resolveImageURL("..", assetBase)).toBe("");
    expect(resolveImageURL("a/../b.png", assetBase)).toBe("");
    expect(resolveImageURL("/abs.png", assetBase)).toBe("");
    expect(resolveImageURL("//cdn.example.com/a.png", assetBase, remoteBase)).toBe("");
    expect(resolveImageURL("javascript:alert(1)", assetBase, remoteBase)).toBe("");
    expect(resolveImageURL("data:image/png;base64,AAA", assetBase)).toBe("data:image/png;base64,AAA");
    expect(resolveImageURL("https://cdn.example.com/a.png", assetBase)).toBe("");
    expect(resolveImageURL("https://cdn.example.com/a.png", assetBase, remoteBase)).toBe(
      oracleRemoteImageURL("https://cdn.example.com/a.png", remoteBase),
    );
  });

  test("renderIconSvg normalizes span for default and row viewBoxes and strips invalid id characters", () => {
    const plain = renderIconSvg({
      id: "bad:id/name!",
      name: "check",
      layers: [{ op: "stroke", d: "M0 0L10 10" }],
    });
    expect((plain.props as { viewBox?: string }).viewBox).toBe("0 0 24 24");
    const row = renderIconSvg({
      id: "ok-id_1",
      name: "check",
      row: true,
      layers: [{ op: "stroke", d: "M0 0L10 10" }],
    });
    expect((row.props as { overflow?: string }).overflow).toBe("visible");
  });

  test("githubConnect handles owner validation, fast skip, multiline refusal scan, and repo omission", () => {
    expect(isGitHubOwner("octocat")).toBe(true);
    expect(isGitHubOwner("a")).toBe(true);
    expect(isGitHubOwner("-bad")).toBe(false);
    expect(isGitHubOwner("bad-")).toBe(false);
    expect(isGitHubOwner("a".repeat(40))).toBe(false);

    const noTick = githubConnectCall({
      id: "t1",
      title: "git push",
      status: "failed",
      command: "git push origin main",
      output: "fatal: github remote rejected",
    });
    expect(noTick).toBeUndefined();

    const refusal = githubConnectCall({
      id: "t2",
      title: "git push",
      status: "failed",
      command: "git push origin main",
      output: `line 1\ncmux github credential: acme/repo: Run \`${GITHUB_CONNECT_CLI}\` [policy.denied owner_not_connected]\nline 3`,
    });
    expect(refusal).toEqual({ reason: "not-installed" });

    const mcpInvalidRepo = githubConnectCall({
      id: "t3",
      title: "mcp__github__get_issue",
      status: "failed",
      output: JSON.stringify({
        structuredContent: {
          error: {
            code: "needs_reauth",
            repo: "bad/..",
            connect: { action: "accounts.githubConnect" },
          },
        },
      }),
    });
    expect(mcpInvalidRepo).toEqual({ reason: "needs-reauth" });
    expect("repo" in (mcpInvalidRepo ?? {})).toBe(false);
  });

  test("recapPoints parses bulleted and plain lines without empty entries", () => {
    expect(recapPoints("", "en")).toEqual([]);
    expect(recapPoints("  \n\n  ", "en")).toEqual([]);
    expect(recapPoints("- First item\n\n- Second item\n", "en")).toEqual(["First item", "Second item"]);
    expect(recapPoints("First sentence. Second sentence.", "en")).toEqual(["First sentence.", "Second sentence."]);
  });

  test("verbsCss formats empty, plain, and escaped verbs identically", () => {
    expect(verbsCss([])).toBe('""');
    expect(verbsCss(["Ran", "Read", "Wrote"])).toBe('"Ran\\A Read\\A Wrote"');
    expect(verbsCss(['Say "hi"', "Path\\to"])).toBe('"Say \\"hi\\"\\A Path\\\\to"');
  });

  test("annotateDiffMetadata classifies binary markers, plain diffs, and mode changes", () => {
    const plain: Record<string, unknown> = { type: "change", hunks: [{}] };
    annotateDiffMetadata(plain, "+hello\n-world\n");
    expect(plain.cmuxDiffMetadataKind).toBeUndefined();

    const gitBin: Record<string, unknown> = { type: "change", hunks: [] };
    annotateDiffMetadata(gitBin, "diff --git a/x b/x\nGIT binary patch\nliteral 0\n");
    expect(gitBin.cmuxDiffMetadataKind).toBe("binary");

    const diffBin: Record<string, unknown> = { type: "change", hunks: [] };
    annotateDiffMetadata(diffBin, "Binary files a/x and b/x differ");
    expect(diffBin.cmuxDiffMetadataKind).toBe("binary");

    const modeOnly: Record<string, unknown> = { type: "change", hunks: [], prevMode: "100644", mode: "100755" };
    annotateDiffMetadata(modeOnly, "old mode 100644\nnew mode 100755\n");
    expect(modeOnly.cmuxDiffMetadataKind).toBe("mode");
  });

  test("contactHandle validates emails and E.164 phone numbers", () => {
    expect(contactHandle("  user@example.com ")).toBe("user@example.com");
    expect(contactHandle(" +1 (415) 555-0199 ")).toBe("+14155550199");
    expect(contactHandle("555-0199")).toBeNull();
    expect(contactHandle("not an email")).toBeNull();
  });

  test("findActiveRange returns first range from CSS.highlights without array spread", () => {
    const prevDescriptor = Object.getOwnPropertyDescriptor(globalThis, "CSS");
    try {
      const fakeRange = { marker: "first" } as unknown as Range;
      const secondRange = { marker: "second" } as unknown as Range;
      const highlights = new Map<string, Set<Range>>([[FIND_ACTIVE_HIGHLIGHT, new Set([fakeRange, secondRange])]]);
      Object.defineProperty(globalThis, "CSS", { value: { highlights }, configurable: true, writable: true });
      expect(findActiveRange()).toBe(fakeRange);

      highlights.set(FIND_ACTIVE_HIGHLIGHT, new Set());
      expect(findActiveRange()).toBeUndefined();
    } finally {
      if (prevDescriptor) {
        Object.defineProperty(globalThis, "CSS", prevDescriptor);
      } else {
        delete (globalThis as { CSS?: unknown }).CSS;
      }
    }
  });
});
