import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useSettingsSelector, useStore } from "../context";
import { Icon } from "../icons";
import { rowsByKey } from "../schema";
import { t, text } from "../strings";
import type { WebKitRuleSite } from "../ops";
import type { EditorProps } from "./types";
import { webKitSiteHost } from "./webKitSiteHost";

export const WEBKIT_SITES_KEY = "browser.learnedWebKitSites";
const NO_SITES: WebKitRuleSite[] = [];
const EMPTY_HOSTS: string[] = [];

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
  const hosts = Array.isArray(value) && value.length > 0 ? value.map(String) : EMPTY_HOSTS;
  const [draft, setDraft] = useState("");
  const [problem, setProblem] = useState<"invalid" | "listed" | null>(null);
  const write = (next: string[]) => void store.set(row.key, next);
  const add = () => {
    if (draft.trim() === "") return;
    const host = webKitSiteHost(draft);
    if (host === null) return setProblem("invalid");
    for (let i = 0; i < ruleSites.length; i += 1) {
      if (coveredBy(host, ruleSites[i]!.site)) return setProblem("listed");
    }
    setProblem(null);
    setDraft("");
    if (!hosts.includes(host)) write([...hosts, host]);
  };
  const siteEnginesTitle = ruleSites.length > 0 ? rowsByKey.get("browser.siteEngines")?.title : undefined;
  const builtInLabel = ruleSites.length > 0 ? t("settingsPage.webKitSites.builtIn") : "";
  const enginesLabel = ruleSites.length > 0 ? (siteEnginesTitle ? text(siteEnginesTitle) : "browser.siteEngines") : "";
  const removeLabel = hosts.length > 0 ? t("settingsPage.remove") : "";
  return (
    <span className="string-map" data-webkit-sites="">
      {ruleSites.map((site) => (
        <span key={`rule:${site.site}`} className="string-map-item" data-webkit-rule={site.site}>
          <span className="string-map-key selectable">{site.site}</span>
          <span className="badge" data-webkit-built-in={site.built_in ? "" : undefined}>
            {site.built_in ? builtInLabel : enginesLabel}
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
            aria-label={`${removeLabel} ${host}`}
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
