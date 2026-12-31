import { describe, expect, mock, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { createTranslator } from "use-intl/core";
import { locales, type Locale } from "../i18n/routing";
import enMessages from "../messages/en.json";
import fixture from "./fixtures/preview-builds-latest.json";

type Messages = typeof enMessages;
const messagesByLocale = {} as Record<Locale, Messages>;
for (const locale of locales) {
  messagesByLocale[locale] = (await import(`../messages/${locale}.json`)).default as Messages;
}

mock.module("next-intl/server", () => ({
  getTranslations: async (options: { locale: Locale; namespace: string }) =>
    createTranslator({
      locale: options.locale,
      // Locales the localization bot has not filled yet fall back to English, as on the site.
      messages: { ...enMessages, ...messagesByLocale[options.locale] } as Messages,
      namespace: options.namespace as never,
    }),
}));

// The header is a client component with its own navigation hooks.
mock.module("../app/[locale]/components/site-header", () => ({
  SiteHeader: ({ section }: { section: string }) => <header>{section}</header>,
}));

const {
  PreviewManifestError,
  detectPreviewVisitor,
  groupPreviewFiles,
  parsePreviewManifest,
  pickPreviewDownloads,
} = await import("../app/[locale]/(landing)/fp/manifest");
const { PREVIEW_BUILDS_DEFAULT_BASE_URL, fetchPreviewManifest, previewBuildsBaseUrl } = await import(
  "../app/[locale]/(landing)/fp/manifest-source"
);
const { PreviewBuild } = await import("../app/[locale]/(landing)/fp/preview-build");
const { generateMetadata } = await import("../app/[locale]/(landing)/fp/page");
const { sitemapEntries } = await import("../app/sitemap");

const BASE = "https://builds.cmux.com";
const page = enMessages.previewBuilds;

function clone(): typeof fixture {
  return structuredClone(fixture);
}

function withFile(change: (file: Record<string, unknown>) => void, index = 0) {
  const manifest = clone();
  change(manifest.files[index] as unknown as Record<string, unknown>);
  return manifest;
}

function hrefs(html: string): string[] {
  return [...html.matchAll(/href="([^"]*)"/g)].map((match) => match[1] ?? "");
}

async function render(locale: Locale, manifest: unknown | null) {
  const state = manifest === null ? { manifest: null } : { manifest: parsePreviewManifest(manifest, BASE), base: BASE };
  return renderToStaticMarkup(await PreviewBuild({ locale, state }));
}

describe("preview build manifest validation", () => {
  test("accepts the release candidate's nine files as published", () => {
    const manifest = parsePreviewManifest(fixture, BASE);
    expect(manifest.version).toBe("0.1.0");
    expect(manifest.build).toBe(8);
    expect(manifest.files).toHaveLength(9);
    expect(manifest.files.map((file) => file.url)).toEqual(fixture.files.map((file) => file.url));
    expect(manifest.files.every((file) => file.url.startsWith(`${BASE}/builds/`))).toBe(true);
  });

  test("refuses a manifest with a missing field", () => {
    for (const manifest of [
      withFile((file) => delete file.sha256),
      withFile((file) => delete file.signed, 3),
      withFile((file) => delete file.url, 8),
      (() => {
        const missing = clone() as Partial<typeof fixture>;
        delete missing.version;
        return missing;
      })(),
      (() => {
        const missing = clone() as Partial<typeof fixture>;
        delete missing.files;
        return missing;
      })(),
    ]) {
      expect(() => parsePreviewManifest(manifest, BASE)).toThrow(PreviewManifestError);
    }
  });

  test("refuses a file URL outside the base's builds folder", () => {
    const name = fixture.files[0]!.name;
    for (const url of [
      `https://example.com/builds/0.1.0-8/${name}`,
      `https://builds.cmux.com.example.com/builds/0.1.0-8/${name}`,
      `http://builds.cmux.com/builds/0.1.0-8/${name}`,
      `https://builds.cmux.com/latest/0.1.0-8/${name}`,
      `https://builds.cmux.com/builds/../${name}`,
      `https://builds.cmux.com/builds/0.1.0-8/other.dmg`,
      `https://builds.cmux.com/builds/0.1.0-8/${name}?redirect=https://example.com`,
      `javascript:alert(1)//${name}`,
    ]) {
      expect(() => parsePreviewManifest(withFile((file) => (file.url = url)), BASE)).toThrow(PreviewManifestError);
    }
  });

  test("refuses a SHA-256 that is not 64 lowercase hex digits", () => {
    const sha = fixture.files[0]!.sha256;
    for (const bad of [sha.slice(1), `${sha}0`, `${sha.slice(1)}g`, sha.toUpperCase(), ""]) {
      expect(() => parsePreviewManifest(withFile((file) => (file.sha256 = bad)), BASE)).toThrow(PreviewManifestError);
    }
  });

  test("refuses another schema, a bad date and duplicate names", () => {
    expect(() => parsePreviewManifest({ ...clone(), schema: 2 }, BASE)).toThrow(PreviewManifestError);
    expect(() => parsePreviewManifest({ ...clone(), date: "yesterday" }, BASE)).toThrow(PreviewManifestError);
    const duplicate = clone();
    duplicate.files.push(duplicate.files[0]!);
    expect(() => parsePreviewManifest(duplicate, BASE)).toThrow(PreviewManifestError);
    expect(() => parsePreviewManifest(null, BASE)).toThrow(PreviewManifestError);
  });

  test("keeps an unknown kind or system, under other files, and ignores extra fields", () => {
    const manifest = clone() as typeof fixture & { channel?: string };
    manifest.channel = "preview";
    manifest.files.push({
      ...fixture.files[0]!,
      name: "cmux-0.1.0-macos-arm64.zip",
      kind: "update-zip",
      url: `${BASE}/builds/0.1.0-8/cmux-0.1.0-macos-arm64.zip`,
      extra: true,
    } as (typeof fixture.files)[number]);
    manifest.files.push({
      ...fixture.files[0]!,
      name: "cmux-0.1.0-freebsd-x64.tar.gz",
      system: "freebsd",
      kind: "tar.gz",
      url: `${BASE}/builds/0.1.0-8/cmux-0.1.0-freebsd-x64.tar.gz`,
    });
    const groups = groupPreviewFiles(parsePreviewManifest(manifest, BASE).files);
    expect(groups.systems.map((group) => group.system)).toEqual(["macos", "windows", "linux"]);
    expect(groups.systems.map((group) => group.files.length)).toEqual([1, 2, 6]);
    expect(groups.other.map((file) => file.name)).toEqual([
      "cmux-0.1.0-macos-arm64.zip",
      "cmux-0.1.0-freebsd-x64.tar.gz",
    ]);
    // Linux rows read deb, rpm, tar.gz whatever the manifest order.
    expect(groups.systems[2]!.files.map((file) => file.kind)).toEqual(["deb", "deb", "rpm", "rpm", "tar.gz", "tar.gz"]);
  });
});

describe("preview build source", () => {
  test("the base is builds.cmux.com unless a plain https override is set", () => {
    expect(PREVIEW_BUILDS_DEFAULT_BASE_URL).toBe(BASE);
    expect(previewBuildsBaseUrl(undefined)).toBe(BASE);
    expect(previewBuildsBaseUrl("  ")).toBe(BASE);
    expect(previewBuildsBaseUrl("https://pub-abc.r2.dev/")).toBe("https://pub-abc.r2.dev");
    expect(previewBuildsBaseUrl("https://pub-abc.r2.dev/preview//")).toBe("https://pub-abc.r2.dev/preview");
    expect(previewBuildsBaseUrl("http://pub-abc.r2.dev")).toBe(BASE);
    expect(previewBuildsBaseUrl("https://user:pass@pub-abc.r2.dev")).toBe(BASE);
    expect(previewBuildsBaseUrl("not a url")).toBe(BASE);
  });

  test("reads latest.json from the base and validates it", async () => {
    const requested: string[] = [];
    const fetchFixture = (async (input: RequestInfo | URL) => {
      requested.push(String(input));
      return new Response(JSON.stringify(fixture), { status: 200 });
    }) as typeof fetch;
    const manifest = await fetchPreviewManifest(BASE, fetchFixture);
    expect(requested).toEqual([`${BASE}/latest.json`]);
    expect(manifest.files).toHaveLength(9);
  });

  test("throws on an HTTP error, a non-JSON body, an oversized body or a foreign manifest", async () => {
    const answer = (body: string, status = 200) => (async () => new Response(body, { status })) as unknown as typeof fetch;
    await expect(fetchPreviewManifest(BASE, answer("not found", 404))).rejects.toThrow();
    await expect(fetchPreviewManifest(BASE, answer("<html>"))).rejects.toThrow();
    await expect(fetchPreviewManifest(BASE, answer(" ".repeat(256 * 1024 + 1)))).rejects.toThrow();
    // A manifest whose files live under another base is refused for this one.
    await expect(fetchPreviewManifest("https://pub-abc.r2.dev", answer(JSON.stringify(fixture)))).rejects.toThrow(
      PreviewManifestError,
    );
  });
});

describe("the visitor's own download", () => {
  const files = fixture.files;
  const mac = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
  const windows = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";
  const chromeLinuxArm = "Mozilla/5.0 (X11; Linux aarch64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36";
  const firefoxUbuntu = "Mozilla/5.0 (X11; Ubuntu; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0";
  const firefoxFedora = "Mozilla/5.0 (X11; Fedora; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0";

  function pick(hints: Parameters<typeof detectPreviewVisitor>[0], list = files) {
    return pickPreviewDownloads(list, detectPreviewVisitor(hints)).map((file) => file.name);
  }

  test("a Mac gets every Mac disk image, since the user agent cannot tell Apple silicon from Intel", () => {
    expect(pick({ userAgent: mac })).toEqual(["cmux-0.1.0-macos-arm64.dmg"]);
    const intel = { ...files[0]!, name: "cmux-0.1.0-macos-x64.dmg", arch: "x64" };
    expect(pick({ userAgent: mac, architecture: "x86", bitness: "64" }, [...files, intel])).toEqual([
      "cmux-0.1.0-macos-arm64.dmg",
      "cmux-0.1.0-macos-x64.dmg",
    ]);
  });

  test("Windows gets the installer for its CPU, and nothing when no build fits", () => {
    expect(pick({ userAgent: windows })).toEqual(["cmux-0.1.0-windows-x64-setup.exe"]);
    expect(pick({ userAgent: windows, platform: "Windows", architecture: "arm", bitness: "64" })).toEqual([]);
  });

  test("Linux gets the package of its distribution when the user agent names one, for its CPU", () => {
    expect(pick({ userAgent: firefoxUbuntu })).toEqual(["cmux_0.1.0_amd64.deb"]);
    expect(pick({ userAgent: firefoxFedora })).toEqual(["cmux-0.1.0-1.x86_64.rpm"]);
    expect(pick({ userAgent: chromeLinuxArm, platform: "Linux" })).toEqual([
      "cmux_0.1.0_arm64.deb",
      "cmux-0.1.0-1.aarch64.rpm",
    ]);
  });

  test("phones, tablets and Chromebooks get no button", () => {
    expect(pick({ userAgent: mac, maxTouchPoints: 5 })).toEqual([]);
    expect(pick({ userAgent: "Mozilla/5.0 (Linux; Android 15; Pixel 9) Chrome/140.0 Mobile" })).toEqual([]);
    expect(pick({ userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)" })).toEqual([]);
    expect(pick({ userAgent: windows, platform: "Chrome OS" })).toEqual([]);
  });
});

describe("cmux.com/fp", () => {
  test("lists every file with its link, size and SHA-256, grouped by system", async () => {
    const html = await render("en", fixture);
    expect(html).toContain('data-preview-state="available"');
    for (const file of fixture.files) {
      expect(html).toContain(`href="${file.url}"`);
      expect(html).toContain(file.sha256);
      expect(html).toContain(`data-preview-file="${file.name}"`);
    }
    const order = ["fp-macos", "fp-windows", "fp-linux"].map((id) => html.indexOf(`id="${id}"`));
    expect(order.every((index) => index >= 0)).toBe(true);
    expect([...order].sort((a, b) => a - b)).toEqual(order);
    expect(html.match(/<table/g)).toHaveLength(3);
    expect(html.match(/<th scope="row"/g)).toHaveLength(9);
    expect(html).toContain(">135.5 MB<");
    expect(html).toContain('dateTime="2026-12-03T20:44:00Z"');
    expect(html).toContain(">a1b2c3d<");
    // Every link on the page is a file the manifest lists.
    expect(new Set(hrefs(html))).toEqual(new Set(fixture.files.map((file) => file.url)));
  });

  test("gives install commands with the manifest's own Linux file names", async () => {
    const html = await render("en", fixture);
    expect(html).toContain("sudo apt install ./cmux_0.1.0_amd64.deb");
    expect(html).toContain("sudo dnf install ./cmux-0.1.0-1.aarch64.rpm");
    expect(html).toContain("tar -xzf cmux-0.1.0-linux-x86_64.tar.gz");
  });

  test("says that the Mac build replaces stable cmux, and warns about an unsigned Windows build only when it is one", async () => {
    const signed = await render("en", fixture);
    expect(signed).toContain(page.install.macosReplaces);
    expect(signed).not.toContain(page.install.windowsUnsigned);
    const unsigned = await render("en", withFile((file) => (file.signed = false), 1));
    expect(unsigned).toContain(page.install.windowsUnsigned);
  });

  test("shows the manifest's notes as escaped text", async () => {
    const html = await render("en", { ...clone(), notes: 'Unsigned <script>alert(1)</script> <a href="https://example.com">x</a>' });
    expect(html).toContain(page.notesTitle);
    expect(html).toContain("&lt;script&gt;");
    expect(html).not.toContain("<script>");
    expect(hrefs(html)).not.toContain("https://example.com");
  });

  test("with no valid manifest it says so and links nothing", async () => {
    const html = await render("en", null);
    expect(html).toContain('data-preview-state="unavailable"');
    expect(html).toContain(page.unavailable);
    expect(hrefs(html)).toEqual([]);
  });

  test("renders in every locale", async () => {
    for (const locale of locales) {
      const html = await render(locale, fixture);
      expect(new Set(hrefs(html))).toEqual(new Set(fixture.files.map((file) => file.url)));
    }
    const ja = await render("ja", fixture);
    expect(ja).toContain(messagesByLocale.ja.previewBuilds.install.title);
  });

  test("is not indexed and not in the sitemap", async () => {
    const metadata = await generateMetadata({ params: Promise.resolve({ locale: "en" }) });
    expect(metadata.robots).toEqual({ index: false, follow: false });
    expect(sitemapEntries().filter((entry) => /\/fp$/.test(new URL(entry.url).pathname))).toEqual([]);
  });
});
