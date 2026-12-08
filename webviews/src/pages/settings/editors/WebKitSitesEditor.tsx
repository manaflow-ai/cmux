import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import { isHost } from "../validate";
import type { WebKitRuleSite } from "../ops";
import type { EditorProps } from "./types";

export const WEBKIT_SITES_KEY = "browser.learnedWebKitSites";
const NO_SITES: WebKitRuleSite[] = [];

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

/** A host-only rule covers its host and every subdomain (`spotify.com` covers `open.spotify.com`). */
function coveredBy(host: string, pattern: string): boolean {
  return !pattern.includes("/") && (host === pattern || host.endsWith(`.${pattern}`));
}

/**
 * Settings > Browser > Sites Moved to WebKit. The `browser.siteEngines` sites the router already
 * sends to WebKit (Spotify, Netflix, ...; the host's `browser_webkit_sites`, read from the same rules
 * the router uses) come first, read-only, the defaults labeled Built-in. Under them, the person's own
 * sites (`browser.learnedWebKitSites`: added here, or by the app when a site's protected media failed
 * in Chromium), each with Remove. The last line adds one with its Add button or Return.
 */
export function WebKitSitesEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const ruleSites = useSettingsSelector((state) => state.host?.browser_webkit_sites) ?? NO_SITES;
  const hosts = Array.isArray(value) ? value.map(String) : [];
  const [draft, setDraft] = useState("");
  const [problem, setProblem] = useState<"invalid" | "listed" | null>(null);
  const write = (next: string[]) => void store.set(row.key, next);
  const add = () => {
    if (draft.trim() === "") return;
    const host = webKitSiteHost(draft);
    if (host === null) return setProblem("invalid");
    if (ruleSites.some((site) => coveredBy(host, site.site))) return setProblem("listed");
    setProblem(null);
    setDraft("");
    if (!hosts.includes(host)) write([...hosts, host]);
  };
  const siteEnginesTitle = rowsByKey.get("browser.siteEngines")?.title;
  return (
    <span className="string-map" data-webkit-sites="">
      {ruleSites.map((site) => (
        <span key={`rule:${site.site}`} className="string-map-item" data-webkit-rule={site.site}>
          <span className="string-map-key selectable">{site.site}</span>
          <span className="badge" data-webkit-built-in={site.built_in ? "" : undefined}>
            {site.built_in
              ? t("settingsPage.webKitSites.builtIn")
              : siteEnginesTitle
                ? text(siteEnginesTitle)
                : "browser.siteEngines"}
          </span>
        </span>
      ))}
      {hosts.map((host) => (
        <span key={`site:${host}`} className="string-map-item" data-webkit-site={host}>
          <span className="string-map-key selectable">{host}</span>
          <Button
            type="button"
            icon
            size="sm"
            variant="ghost"
            className="icon-button"
            aria-label={`${t("settingsPage.remove")} ${host}`}
            disabled={disabled}
            onClick={() => write(hosts.filter((item) => item !== host))}
          >
            <Icon name="xmark" />
          </Button>
        </span>
      ))}
      {/* A form, so Return in the field adds as the Add button does. */}
      <form
        className="string-map-item"
        onSubmit={(event) => {
          event.preventDefault();
          add();
        }}
      >
        <Input
          className="field token-input"
          type="text"
          spellCheck={false}
          data-webkit-new-site=""
          value={draft}
          placeholder={t("settingsPage.hostPlaceholder")}
          disabled={disabled}
          aria-labelledby={labelId}
          aria-invalid={problem !== null}
          onChange={(event) => {
            setDraft(event.currentTarget.value);
            if (problem) setProblem(null);
          }}
        />
        <Button type="submit" className="button" data-webkit-add="" disabled={disabled}>
          {t("settingsPage.add")}
        </Button>
      </form>
      {problem && (
        <span className="field-error" role="alert">
          {t(problem === "invalid" ? "settingsPage.invalidHost" : "settingsPage.webKitSites.alreadyListed")}
        </span>
      )}
    </span>
  );
}
