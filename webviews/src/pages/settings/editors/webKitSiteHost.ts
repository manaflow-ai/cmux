import { isHost } from "../validate";

/**
 * What a typed site is stored as, the way the app reads `browser.learnedWebKitSites`
 * (`BrowserSiteEngines.learnedPattern`): lowercase, no scheme, `*.` or trailing dot or slash.
 * Null when it names no host (a path, a space, an empty field).
 */
export function webKitSiteHost(raw: string): string | null {
  let host = raw.trim().toLowerCase();
  const scheme = host.indexOf("://");
  if (scheme >= 0) host = host.slice(scheme + 3);
  if (host.startsWith("*.")) host = host.slice(2);
  host = host.replace(/[./]+$/, "");
  return host !== "" && !host.includes("/") && isHost(host) ? host : null;
}
