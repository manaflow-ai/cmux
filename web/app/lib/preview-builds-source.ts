import { cacheLife } from "next/cache";
import { unstable_rethrow } from "next/navigation";
import { parsePreviewManifest, type PreviewManifest } from "./preview-builds";

/**
 * Where the release pipeline publishes cmux preview builds: `<base>/latest.json`
 * and `<base>/builds/...`. `CMUX_PREVIEW_BUILDS_BASE_URL` overrides it (an
 * https origin, optionally with a path, no trailing slash needed).
 */
export const PREVIEW_BUILDS_DEFAULT_BASE_URL = "https://builds.cmux.com";

const MANIFEST_TIMEOUT_MS = 5_000;
const MAX_MANIFEST_BYTES = 256 * 1024;

/** The configured base, or the default when the override is unset or not a plain https URL. */
export function previewBuildsBaseUrl(
  configured: string | undefined = process.env.CMUX_PREVIEW_BUILDS_BASE_URL,
): string {
  const value = configured?.trim();
  if (!value) return PREVIEW_BUILDS_DEFAULT_BASE_URL;
  try {
    const url = new URL(value);
    if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) {
      throw new Error("not a plain https URL");
    }
    return `${url.origin}${url.pathname}`.replace(/\/+$/, "");
  } catch (error) {
    console.error("preview_builds.invalid_base_url", error);
    return PREVIEW_BUILDS_DEFAULT_BASE_URL;
  }
}

/** Reads and validates `<base>/latest.json`. Throws on any failure. */
export async function fetchPreviewManifest(
  base: string,
  fetchImplementation: typeof globalThis.fetch = globalThis.fetch,
): Promise<PreviewManifest> {
  const response = await fetchImplementation(`${base}/latest.json`, {
    cache: "no-store",
    headers: { Accept: "application/json" },
    signal: AbortSignal.timeout(MANIFEST_TIMEOUT_MS),
  });
  if (!response.ok) throw new Error(`the preview manifest returned HTTP ${response.status}`);
  const text = await response.text();
  if (text.length > MAX_MANIFEST_BYTES) throw new Error("the preview manifest is too large");
  return parsePreviewManifest(JSON.parse(text), base);
}

export type PreviewBuildState = { manifest: PreviewManifest; base: string } | { manifest: null };

/**
 * The newest preview build, cached for about a minute on the server. A
 * failure is cached for less, so the page shows a new build soon after the
 * pipeline publishes it, and a prerender with no manifest does not stick.
 */
export async function loadPreviewBuild(): Promise<PreviewBuildState> {
  "use cache";
  const base = previewBuildsBaseUrl();
  try {
    const manifest = await fetchPreviewManifest(base);
    cacheLife({ stale: 60, revalidate: 60, expire: 300 });
    return { manifest, base };
  } catch (error) {
    // Next's own signals (an ended prerender) are not a missing manifest.
    unstable_rethrow(error);
    console.error("preview_builds.unavailable", error);
    cacheLife({ stale: 30, revalidate: 30, expire: 60 });
    return { manifest: null };
  }
}
