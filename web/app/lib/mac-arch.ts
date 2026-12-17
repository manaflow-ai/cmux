import { DEFAULT_MAC_DOWNLOAD_ARCH, type MacDownloadArch } from "./download";

export interface UserAgentHighEntropyHints {
  platform?: string;
  architecture?: string;
}

interface NavigatorWithUAData extends Navigator {
  userAgentData?: {
    platform?: string;
    getHighEntropyValues?: (
      hints: readonly string[],
    ) => Promise<UserAgentHighEntropyHints>;
  };
}

/**
 * Infers Mac architecture from Chromium User-Agent Client Hints.
 * Returns null when hints are absent, non-macOS, or inconclusive.
 */
export function detectMacArchFromHints(
  hints: UserAgentHighEntropyHints | null | undefined,
): MacDownloadArch | null {
  if (!hints) return null;
  const platform = hints.platform?.toLowerCase() ?? "";
  if (!platform.includes("mac")) return null;
  const arch = hints.architecture?.toLowerCase() ?? "";
  if (arch === "x86" || arch === "x86_64" || arch === "x64") return "x86_64";
  if (arch === "arm" || arch === "arm64") return "arm64";
  return null;
}

/**
 * Infers Mac architecture from a WebGL renderer string on macOS.
 * Only returns x86_64 when a discrete/integrated non-Apple GPU is explicitly
 * reported; software renderers and unknown strings stay inconclusive so the
 * caller keeps the Apple Silicon default.
 */
export function detectMacArchFromRenderer(
  renderer: string | null | undefined,
  isMac: boolean,
): MacDownloadArch | null {
  if (!isMac || !renderer) return null;
  const lower = renderer.toLowerCase();
  if (lower.includes("apple")) return "arm64";
  if (
    lower.includes("intel") ||
    lower.includes("amd") ||
    lower.includes("radeon") ||
    lower.includes("nvidia")
  ) {
    return "x86_64";
  }
  return null;
}

function isMacNavigator(nav: Navigator): boolean {
  const uaDataPlatform = (nav as NavigatorWithUAData).userAgentData?.platform;
  if (uaDataPlatform) return uaDataPlatform.toLowerCase().includes("mac");
  const platform = nav.platform ?? "";
  const ua = nav.userAgent ?? "";
  return /mac/i.test(platform) || /macintosh|mac os x/i.test(ua);
}

function readWebGLRenderer(): string | null {
  if (typeof document === "undefined") return null;
  try {
    const canvas = document.createElement("canvas");
    const gl =
      canvas.getContext("webgl") ??
      (canvas.getContext("experimental-webgl") as WebGLRenderingContext | null);
    if (!gl) return null;
    const debugInfo = gl.getExtension("WEBGL_debug_renderer_info");
    const renderer = debugInfo
      ? gl.getParameter(debugInfo.UNMASKED_RENDERER_WEBGL)
      : gl.getParameter(gl.RENDERER);
    gl.getExtension("WEBGL_lose_context")?.loseContext();
    return typeof renderer === "string" ? renderer : null;
  } catch {
    return null;
  }
}

let cachedArchPromise: Promise<MacDownloadArch> | null = null;

/**
 * Detects the visitor's Mac architecture in the browser, defaulting to arm64
 * (Apple Silicon) when not on macOS or when detection is inconclusive.
 */
export function detectClientMacArch(): Promise<MacDownloadArch> {
  if (typeof navigator === "undefined") {
    return Promise.resolve(DEFAULT_MAC_DOWNLOAD_ARCH);
  }
  if (!cachedArchPromise) {
    cachedArchPromise = (async () => {
      const nav = navigator as NavigatorWithUAData;
      try {
        const hints = await nav.userAgentData?.getHighEntropyValues?.([
          "architecture",
          "platform",
        ]);
        const fromHints = detectMacArchFromHints(hints);
        if (fromHints) return fromHints;
      } catch {
        // Ignore UA-CH failures and fall back to WebGL probing.
      }
      const fromRenderer = detectMacArchFromRenderer(
        readWebGLRenderer(),
        isMacNavigator(nav),
      );
      return fromRenderer ?? DEFAULT_MAC_DOWNLOAD_ARCH;
    })();
  }
  return cachedArchPromise;
}
