// Expanded profile editor panel for Settings > Browser Profiles: identity (live avatar preview,
// auto-saving name, color swatches, curated visual icon picker + native full icon picker),
// extensions, optional proxy, inline clear browsing data, and separated danger zone.
import { useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useStore } from "../context";
import type { BrowserProfile, HostLists, WireError } from "../ops";
import { t } from "../strings";
import { ProfileAvatar, ProfileColorSwatches, ProfileIconGrid } from "./BrowserProfileAvatar";

const CLEAR_RANGES = ["hour", "today", "week", "month", "all"] as const;
const CLEAR_KINDS = ["history", "cookies", "cache"] as const;
const PROXY_SCHEMES = ["http", "https", "socks5"] as const;

export function BrowserProfileEditor({
  profile,
  colors,
}: {
  profile: BrowserProfile;
  colors: HostLists["profile_colors"];
}) {
  const store = useStore();
  const target = `browser-profile:${profile.id}`;
  const fill = colors.find((c) => c.name === profile.color)?.fill;

  const [draft, setDraft] = useState({ forName: profile.name, name: profile.name });
  const name = draft.forName === profile.name ? draft.name : profile.name;
  const trimmedName = name.trim();
  const nameValid = trimmedName.length > 0 && trimmedName.length <= 64;
  const nameDirty = nameValid && trimmedName !== profile.name;

  const run = (action: Parameters<typeof store.runAction>[0], args: Record<string, unknown> = {}) =>
    void store.runAction(action, args, target);

  const commitName = () => {
    if (!nameValid) {
      setDraft({ forName: profile.name, name: profile.name });
      return;
    }
    if (trimmedName !== profile.name) run("browserProfile.rename", { name: trimmedName });
  };

  return (
    <div className="bp-editor host-form">
      <div className="bp-identity-row">
        <button
          type="button"
          className="bp-avatar-btn"
          aria-label={t("settingsWindow.profileIcon")}
          title="Choose icon…"
          onClick={() => run("browserProfile.setIcon")}
        >
          <ProfileAvatar name={trimmedName || profile.name} icon={profile.icon} fill={fill} size="lg" />
        </button>
        <div className="bp-name-col">
          <label className="bp-label" htmlFor={`bp-name-${profile.id}`}>
            {t("settingsWindow.profileName")}
          </label>
          <div className="bp-name-input-row">
            <Input
              id={`bp-name-${profile.id}`}
              className="field"
              aria-label={t("settingsWindow.profileName")}
              maxLength={64}
              value={name}
              onChange={(event) => setDraft({ forName: profile.name, name: event.target.value })}
              onBlur={commitName}
              onKeyDown={(event) => {
                if (event.key === "Enter") commitName();
                if (event.key === "Escape") setDraft({ forName: profile.name, name: profile.name });
              }}
            />
            {nameDirty && (
              <Button
                type="button"
                className="button"
                onMouseDown={(event) => event.preventDefault()}
                onClick={commitName}
              >
                Save
              </Button>
            )}
          </div>
        </div>
      </div>

      <div className="bp-section">
        <span className="bp-label">{t("settingsWindow.profileColor")}</span>
        <ProfileColorSwatches
          colors={colors}
          selected={profile.color}
          onSelect={(color) => {
            if (color) run("browserProfile.setColor", { color });
            else run("browserProfile.clearColor");
          }}
        />
      </div>

      <div className="bp-section">
        <div className="bp-section-head">
          <span className="bp-label">{t("settingsWindow.profileIcon")}</span>
          <button
            type="button"
            className="bp-link-btn"
            data-choose-icon=""
            onClick={() => run("browserProfile.setIcon")}
          >
            Choose Icon…
          </button>
        </div>
        <ProfileIconGrid
          name={trimmedName || profile.name}
          selected={profile.icon}
          onSelect={(icon) => {
            if (icon) run("browserProfile.setIcon", { icon });
            else run("browserProfile.clearIcon");
          }}
        />
      </div>

      <div className="bp-subrows">
        <div className="bp-subrow">
          <div className="bp-subrow-copy">
            <span className="bp-subrow-title">Extensions</span>
            <span className="bp-subrow-help">Manage browser extensions installed for this profile.</span>
          </div>
          <Button type="button" className="button" onClick={() => run("browserProfile.manageExtensions")}>
            {t("action.browserProfile.manageExtensions").replace(/…$/, "")}
          </Button>
        </div>

        <ProfileProxyRow profile={profile} target={target} />
      </div>

      <ClearBrowsingDataPanel target={target} />

      {!profile.is_default && (
        <div className="bp-danger-zone">
          <div className="bp-subrow-copy">
            <span className="bp-subrow-title">{t("settingsWindow.deleteProfile")}</span>
            <span className="bp-subrow-help">
              Removes cookies, history, extensions, and saved logins for this profile.
            </span>
          </div>
          <Button
            danger
            type="button"
            className="button danger"
            data-delete-profile=""
            onClick={() => run("browserProfile.delete")}
          >
            {t("settingsWindow.deleteProfile")}
          </Button>
        </div>
      )}
    </div>
  );
}

function ProfileProxyRow({ profile, target }: { profile: BrowserProfile; target: string }) {
  const store = useStore();
  const [editing, setEditing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const current = profile.proxy ?? null;
  const [scheme, setScheme] = useState<(typeof PROXY_SCHEMES)[number]>(
    (current?.scheme as (typeof PROXY_SCHEMES)[number]) ?? "http",
  );
  const [host, setHost] = useState(current?.host ?? "");
  const [port, setPort] = useState(current ? String(current.port) : "8080");

  const summary = current ? `${current.scheme}://${current.host}:${current.port}` : "Direct connection";
  const trimmedHost = host.trim();
  const trimmedPort = port.trim();
  const validPort = /^\d{1,5}$/.test(trimmedPort) && Number(trimmedPort) >= 1 && Number(trimmedPort) <= 65535;
  const canSave = trimmedHost.length > 0 && validPort;

  const saveProxy = async () => {
    if (!canSave) return;
    setError(null);
    const reply = await store.runAction(
      "browserProfile.setProxy",
      { scheme, host: trimmedHost, port: Number(trimmedPort) },
      target,
    );
    if (!reply.ok) {
      setError(reply.error.message || "Could not update proxy.");
      return;
    }
    setEditing(false);
  };

  return (
    <div className="bp-section" data-profile-proxy="">
      <div className="bp-subrow">
        <div className="bp-subrow-copy">
          <span className="bp-subrow-title">Network Proxy</span>
          <span className="bp-subrow-help">{summary}</span>
        </div>
        <div className="bp-row-trailing">
          {current && !editing && (
            <Button
              type="button"
              className="button"
              onClick={() => void store.runAction("browserProfile.clearProxy", {}, target)}
            >
              Clear
            </Button>
          )}
          <Button
            type="button"
            className="button"
            onClick={() => {
              setError(null);
              if (!editing) {
                setScheme((current?.scheme as (typeof PROXY_SCHEMES)[number]) ?? "http");
                setHost(current?.host ?? "");
                setPort(current ? String(current.port) : "8080");
              }
              setEditing(!editing);
            }}
          >
            {editing ? "Cancel" : current ? "Edit" : "Configure"}
          </Button>
        </div>
      </div>

      {editing && (
        <div
          className="bp-proxy-form"
          onKeyDown={(event) => {
            if (event.key === "Escape") {
              setError(null);
              setEditing(false);
            }
          }}
        >
          <select
            className="field bp-proxy-scheme"
            aria-label="Proxy scheme"
            value={scheme}
            onChange={(event) => setScheme(event.target.value as (typeof PROXY_SCHEMES)[number])}
          >
            {PROXY_SCHEMES.map((s) => (
              <option key={s} value={s}>
                {s.toUpperCase()}
              </option>
            ))}
          </select>
          <Input
            className="field bp-proxy-host"
            aria-label="Proxy host"
            placeholder="127.0.0.1"
            value={host}
            onChange={(event) => setHost(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void saveProxy();
            }}
          />
          <Input
            className="field bp-proxy-port"
            aria-label="Proxy port"
            placeholder="8080"
            inputMode="numeric"
            value={port}
            onChange={(event) => setPort(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") void saveProxy();
            }}
          />
          <Button type="button" primary className="button" disabled={!canSave} onClick={() => void saveProxy()}>
            Save Proxy
          </Button>
          {error && (
            <span className="row-error clear-browsing-data-error" role="alert">
              {error}
            </span>
          )}
        </div>
      )}
    </div>
  );
}

/**
 * A profile's Clear Browsing Data (cx-d0d.23): time range (last hour default) and kinds to clear,
 * inline in the profile's editor, running `browserProfile.clearBrowsingData`.
 */
function ClearBrowsingDataPanel({ target }: { target: string }) {
  const store = useStore();
  const [range, setRange] = useState<(typeof CLEAR_RANGES)[number]>("hour");
  const [kinds, setKinds] = useState<Record<(typeof CLEAR_KINDS)[number], boolean>>({
    history: true,
    cookies: true,
    cache: true,
  });
  const [cleared, setCleared] = useState(false);
  const [error, setError] = useState<WireError | null>(null);
  const title = t("action.browserProfile.clearBrowsingData").replace(/…$/, "");

  const clear = async () => {
    setCleared(false);
    setError(null);
    const reply = await store.runAction("browserProfile.clearBrowsingData", { range, ...kinds }, target);
    if (!reply.ok) {
      setError(reply.error);
      return;
    }
    if (typeof reply.value === "object" && reply.value !== null && "ran" in reply.value && reply.value.ran === false) {
      setError({ code: "cmux.app.action_refused", message: "action refused" });
      return;
    }
    setCleared(true);
  };

  const errorText = error
    ? error.code === "cmux.browser.clear_refused"
      ? t("settingsWindow.browsingDataClearRefused")
      : t("settingsWindow.browsingDataClearFailed")
    : null;

  return (
    <div className="bp-clear-panel host-field" data-clear-browsing-data="">
      <div className="bp-subrow-copy">
        <span className="bp-subrow-title">{title}</span>
        <span className="bp-subrow-help">Remove saved history, cookies, or cached files for this profile.</span>
      </div>
      <div className="bp-clear-controls">
        <select
          className="field"
          aria-label={title}
          value={range}
          onChange={(event) => {
            setCleared(false);
            setRange(event.target.value as (typeof CLEAR_RANGES)[number]);
          }}
        >
          {CLEAR_RANGES.map((value) => (
            <option key={value} value={value}>
              {t(`argument.history.range.${value}`)}
            </option>
          ))}
        </select>
        <div className="bp-clear-kinds">
          {CLEAR_KINDS.map((kind) => (
            <label key={kind} className="bp-check">
              <input
                type="checkbox"
                name={kind}
                aria-label={t(`argument.browsingData.${kind}`)}
                checked={kinds[kind]}
                onChange={(event) => {
                  setCleared(false);
                  setKinds((prev) => ({ ...prev, [kind]: event.target.checked }));
                }}
              />
              <span>{t(`argument.browsingData.${kind}`)}</span>
            </label>
          ))}
        </div>
        <Button
          danger
          type="button"
          className="button danger"
          data-clear=""
          disabled={!CLEAR_KINDS.some((kind) => kinds[kind])}
          onClick={() => void clear()}
        >
          {title}
        </Button>
        {cleared && (
          <output className="row-help" data-cleared="">
            {t("settingsWindow.browsingDataCleared")}
          </output>
        )}
        {errorText && (
          <output className="row-error clear-browsing-data-error" role="alert" data-clear-error="">
            {errorText}
          </output>
        )}
      </div>
    </div>
  );
}
