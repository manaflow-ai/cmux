// Settings > Browser Profiles: dedicated profile manager (Chrome/Firefox pattern).
// Lists every profile with its avatar, color, default status, and cookie/site summary;
// supports rename, avatar/color customization, set-default, delete with inline confirm,
// hiding internal/test profiles behind a toggle, Clear Browsing Data, and Add Profile.
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useEffect, useId, useMemo, useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { graphemePrefix } from "../../../ui/initials";
import { useSettingsState, useStore } from "../context";
import { Switch } from "../editors/ToggleEditor";
import type { BrowserProfile, BrowserProfileCookieSummary, HostLists, WireError } from "../ops";
import { BROWSER_PROFILE_STATS_KEY, browserProfileStatsQuery } from "../sectionQueries";
import { t } from "../strings";

const ASSET_ICON = /^(image|svg):sha256-[0-9a-f]{64}$/;
// Require at least 2 chars so single-character ASCII icons ("a", "1") render as text instead of an empty symbol mask.
const SF_SYMBOL = /^[a-z0-9][a-z0-9.]+$/;
const AGENT_BROWSER_PROFILE_ID = "a9e70000-0000-4000-8000-00000000c0de";
const INTERNAL_PREFIXES = ["lab-", "lab_", "e2e-", "e2e_", "test-", "test_", "probe-", "probe_", "smoke-", "smoke_"] as const;
const INTERNAL_SUFFIXES = ["-lab", "_lab", "-probe", "_probe"] as const;
const INTERNAL_CONTAINS = ["-lab-", "_lab_", "browser-lab"] as const;

const AVATAR_PRESETS = [
  { symbol: "person.fill", label: "Person" },
  { symbol: "briefcase.fill", label: "Work" },
  { symbol: "house.fill", label: "Home" },
  { symbol: "terminal.fill", label: "Developer" },
  { symbol: "globe", label: "Web" },
  { symbol: "wrench.and.screwdriver.fill", label: "Tools" },
  { symbol: "building.2.fill", label: "Company" },
  { symbol: "book.fill", label: "Reading" },
] as const;

const CLEAR_RANGES = ["hour", "today", "week", "month", "all"] as const;
const CLEAR_KINDS = ["history", "cookies", "cache"] as const;

/** Mirrors Swift `ActionRegistry.isInternalBrowserProfile(id:name:)` when the host omits `is_internal`. */
export function isInternalBrowserProfile(profile: Pick<BrowserProfile, "id" | "name" | "is_internal">): boolean {
  if (typeof profile.is_internal === "boolean") return profile.is_internal;
  if (profile.id.toLowerCase() === AGENT_BROWSER_PROFILE_ID) return true;
  const trimmed = profile.name.trim().toLowerCase();
  if (!trimmed) return false;
  if (INTERNAL_PREFIXES.some((prefix) => trimmed.startsWith(prefix))) return true;
  if (INTERNAL_SUFFIXES.some((suffix) => trimmed.endsWith(suffix))) return true;
  if (INTERNAL_CONTAINS.some((part) => trimmed.includes(part))) return true;
  return false;
}

function canDeleteProfile(profile: BrowserProfile): boolean {
  if (typeof profile.can_delete === "boolean") return profile.can_delete;
  const isBuiltIn = profile.is_built_in ?? (profile.id === "default" || profile.id === "p-default");
  return !isBuiltIn && !profile.is_default;
}

function formatCookieSummary(stats: BrowserProfileCookieSummary | undefined): string | null {
  if (!stats) return null;
  if (stats.cookie_count === 0) return "No cookies yet";
  const countLabel = stats.cookie_count === 1 ? "1 cookie" : `${stats.cookie_count.toLocaleString()} cookies`;
  if (stats.sites.length === 0) return countLabel;
  const shown = stats.sites.slice(0, 3);
  const extra = Math.max(0, stats.site_count - shown.length);
  const sitesText = extra > 0 ? `${shown.join(", ")}, +${extra}` : shown.join(", ");
  return `${countLabel} · ${sitesText}`;
}

function SymbolGlyph({ symbol, size = 15 }: { symbol: string; size?: number }) {
  const maskId = `bp-sym-${useId().replace(/[^A-Za-z0-9_-]/g, "")}`;
  const href = `symbol/${encodeURIComponent(encodeURIComponent(symbol))}`;
  return (
    <svg
      className="bp-symbol-glyph"
      data-symbol={symbol}
      viewBox="0 0 16 16"
      width={size}
      height={size}
      aria-hidden="true"
    >
      <mask id={maskId} style={{ maskType: "alpha" }}>
        <image href={href} width="16" height="16" preserveAspectRatio="xMidYMid meet" />
      </mask>
      <rect width="16" height="16" fill="currentColor" mask={`url(#${maskId})`} />
    </svg>
  );
}

function ProfileAvatar({
  icon,
  name,
  fill,
}: {
  icon: string | null | undefined;
  name: string;
  fill: string | undefined;
}) {
  const isAsset = icon != null && ASSET_ICON.test(icon);
  const isSymbol = icon != null && !isAsset && SF_SYMBOL.test(icon);
  return (
    <span className="host-avatar bp-avatar" style={!isAsset && fill ? { background: fill } : undefined} aria-hidden="true">
      {isAsset && icon ? (
        <img className="host-avatar-image" alt="" src={`icon/${encodeURIComponent(icon)}`} />
      ) : isSymbol && icon ? (
        <SymbolGlyph symbol={icon} size={15} />
      ) : icon ? (
        icon
      ) : (
        graphemePrefix(name, 1).toUpperCase() || "?"
      )}
    </span>
  );
}

export function BrowserProfilesPage() {
  const { host } = useSettingsState();
  const store = useStore();
  const statsQuery = useQuery({
    ...browserProfileStatsQuery(store),
    enabled: host != null,
  });

  if (!host) return null;
  return <BrowserProfilesContent host={host} stats={statsQuery.data?.profiles ?? null} />;
}

function BrowserProfilesContent({
  host,
  stats,
}: {
  host: HostLists;
  stats: Record<string, BrowserProfileCookieSummary> | null;
}) {
  const store = useStore();
  const [expandedId, setExpandedId] = useState<string | null>(null);
  const [pendingCreateKnownIds, setPendingCreateKnownIds] = useState<Set<string> | null>(null);
  const [showInternal, setShowInternal] = useState(false);
  const [creating, setCreating] = useState(false);
  const [pageError, setPageError] = useState<string | null>(null);

  const { regularProfiles, internalProfiles } = useMemo(() => {
    const regular: BrowserProfile[] = [];
    const internal: BrowserProfile[] = [];
    for (const profile of host.browser_profiles) {
      if (isInternalBrowserProfile(profile) && !profile.is_default) internal.push(profile);
      else regular.push(profile);
    }
    return { regularProfiles: regular, internalProfiles: internal };
  }, [host.browser_profiles]);

  const defaultProfile = useMemo(
    () => host.browser_profiles.find((profile) => profile.is_default) ?? host.browser_profiles[0] ?? null,
    [host.browser_profiles],
  );

  // When a newly created profile arrives from the host, promote it into `expandedId` once so
  // subsequent edits (rename, color, icon) keep the row open.
  const newlyCreatedId = useMemo(() => {
    if (!pendingCreateKnownIds) return null;
    return host.browser_profiles.find((profile) => !pendingCreateKnownIds.has(profile.id))?.id ?? null;
  }, [host.browser_profiles, pendingCreateKnownIds]);

  useEffect(() => {
    if (!newlyCreatedId) return;
    setExpandedId(newlyCreatedId);
    setPendingCreateKnownIds(null);
  }, [newlyCreatedId]);

  const activeExpandedId =
    newlyCreatedId ??
    (expandedId && host.browser_profiles.some((profile) => profile.id === expandedId) ? expandedId : null);

  const addProfile = async () => {
    if (creating) return;
    setCreating(true);
    setPageError(null);
    const known = new Set(host.browser_profiles.map((profile) => profile.id));
    setPendingCreateKnownIds(known);
    try {
      const reply = await store.runAction("browserProfile.new");
      if (!reply.ok) {
        setPendingCreateKnownIds(null);
        setPageError(reply.error.message);
      } else if (
        typeof reply.value === "object" &&
        reply.value !== null &&
        "ran" in reply.value &&
        reply.value.ran === false
      ) {
        setPendingCreateKnownIds(null);
        setPageError("Couldn’t create browser profile.");
      }
    } finally {
      setCreating(false);
    }
  };

  const countText = regularProfiles.length === 1 ? "1 profile" : `${regularProfiles.length} profiles`;
  const hiddenHint =
    internalProfiles.length > 0 && !showInternal ? ` · ${internalProfiles.length} internal hidden` : "";

  const internalToggleHelp = showInternal
    ? internalProfiles.length === 1
      ? "Showing 1 internal or test profile"
      : `Showing ${internalProfiles.length} internal or test profiles`
    : internalProfiles.length === 1
      ? "1 hidden profile used by agents, labs, or tests"
      : `${internalProfiles.length} hidden profiles used by agents, labs, or tests`;

  return (
    <div className="bp-page" data-browser-profiles-page="">
      <div className="bp-header-bar">
        <div className="bp-header-meta">
          <span className="bp-count" data-profile-count="">
            {countText}
            {hiddenHint}
          </span>
        </div>
        <Button
          type="button"
          className="button bp-add-button"
          data-new-profile=""
          disabled={creating}
          onClick={() => void addProfile()}
        >
          {t("settingsWindow.newBrowserProfile")}
        </Button>
      </div>

      {pageError && (
        <div className="row-error" role="alert" data-profiles-page-error="">
          {pageError}
        </div>
      )}

      <section className="group" data-card="browserProfiles">
        <div className="rows">
          {regularProfiles.map((profile) => (
            <ProfileRow
              key={profile.id}
              profile={profile}
              colors={host.profile_colors}
              stats={stats?.[profile.id]}
              defaultProfileName={defaultProfile?.name ?? "Default"}
              internal={false}
              expanded={activeExpandedId === profile.id}
              onToggle={() => {
                setPendingCreateKnownIds(null);
                setExpandedId(activeExpandedId === profile.id ? null : profile.id);
              }}
            />
          ))}
        </div>
      </section>

      {internalProfiles.length > 0 && (
        <section className="group" data-internal-profiles-section="">
          <div className="rows">
            <div className="row bp-internal-toggle-row">
              <div className="row-main">
                <div className="row-label">
                  <div className="row-title">Show internal and test profiles</div>
                  <div className="row-help" data-internal-toggle-help="">
                    {internalToggleHelp}
                  </div>
                </div>
                <Switch
                  checked={showInternal}
                  aria-label="Show internal and test profiles"
                  data-toggle-internal-profiles=""
                  onChange={setShowInternal}
                />
              </div>
            </div>
            {showInternal &&
              internalProfiles.map((profile) => (
                <ProfileRow
                  key={profile.id}
                  profile={profile}
                  colors={host.profile_colors}
                  stats={stats?.[profile.id]}
                  defaultProfileName={defaultProfile?.name ?? "Default"}
                  internal
                  expanded={activeExpandedId === profile.id}
                  onToggle={() => {
                    setPendingCreateKnownIds(null);
                    setExpandedId(activeExpandedId === profile.id ? null : profile.id);
                  }}
                />
              ))}
          </div>
        </section>
      )}
    </div>
  );
}

function ProfileRow({
  profile,
  colors,
  stats,
  defaultProfileName,
  internal,
  expanded,
  onToggle,
}: {
  profile: BrowserProfile;
  colors: HostLists["profile_colors"];
  stats: BrowserProfileCookieSummary | undefined;
  defaultProfileName: string;
  internal: boolean;
  expanded: boolean;
  onToggle: () => void;
}) {
  const fill = colors.find((color) => color.name === profile.color)?.fill;
  const cookieLine = formatCookieSummary(stats);
  const metaParts = [cookieLine, profile.source].filter(Boolean);

  return (
    <div className={expanded ? "row bp-row bp-row-expanded" : "row bp-row"} data-profile={profile.id}>
      <button type="button" className="row-main host-toggle bp-row-toggle" aria-expanded={expanded} onClick={onToggle}>
        <ProfileAvatar icon={profile.icon} name={profile.name} fill={fill} />
        <span className="row-label bp-row-label">
          <span className="bp-row-heading">
            <span className="row-title">{profile.name}</span>
            {profile.is_default && (
              <span className="bp-badge bp-badge-default" data-default-badge="">
                Default
              </span>
            )}
            {internal && (
              <span className="bp-badge bp-badge-internal" data-internal-badge="">
                Internal
              </span>
            )}
          </span>
          {metaParts.length > 0 && (
            <span className="row-help bp-row-meta" data-profile-meta="">
              {metaParts.join(" · ")}
            </span>
          )}
        </span>
        <span className="bp-chevron" aria-hidden="true">
          <svg viewBox="0 0 12 12" width="12" height="12">
            <path
              d="M4.25 2.5L7.75 6L4.25 9.5"
              fill="none"
              stroke="currentColor"
              strokeWidth="1.5"
              strokeLinecap="round"
              strokeLinejoin="round"
            />
          </svg>
        </span>
      </button>

      {expanded && (
        <ProfileEditor
          profile={profile}
          colors={colors}
          stats={stats}
          defaultProfileName={defaultProfileName}
        />
      )}
    </div>
  );
}

/** Mounted only while the profile row is expanded so drafts, errors, and delete confirmation reset cleanly on collapse. */
function ProfileEditor({
  profile,
  colors,
  stats,
  defaultProfileName,
}: {
  profile: BrowserProfile;
  colors: HostLists["profile_colors"];
  stats: BrowserProfileCookieSummary | undefined;
  defaultProfileName: string;
}) {
  const store = useStore();
  const target = `browser-profile:${profile.id}`;
  const deletable = canDeleteProfile(profile);
  const hasAssetIcon = profile.icon != null && ASSET_ICON.test(profile.icon);
  const editableIconValue = hasAssetIcon ? "" : (profile.icon ?? "");

  // Independent draft keys so changing icon/color never clobbers an unsaved name (and vice versa).
  const [nameDraft, setNameDraft] = useState({ for: profile.name, value: profile.name });
  const [iconDraft, setIconDraft] = useState({ for: editableIconValue, value: editableIconValue });
  const name = nameDraft.for === profile.name ? nameDraft.value : profile.name;
  const icon = iconDraft.for === editableIconValue ? iconDraft.value : editableIconValue;

  const [confirmingDelete, setConfirmingDelete] = useState(false);
  const [busyAction, setBusyAction] = useState<string | null>(null);
  const [rowError, setRowError] = useState<string | null>(null);

  const runAction = async (
    action: Parameters<typeof store.runAction>[0],
    args: Record<string, unknown> = {},
  ): Promise<boolean> => {
    setRowError(null);
    const reply = await store.runAction(action, args, target);
    if (!reply.ok) {
      setRowError(reply.error.message);
      return false;
    }
    if (typeof reply.value === "object" && reply.value !== null && "ran" in reply.value && reply.value.ran === false) {
      setRowError("Action refused");
      return false;
    }
    return true;
  };

  const trimmedName = name.trim();
  const nameChanged = trimmedName.length > 0 && trimmedName !== profile.name;

  const saveRename = async () => {
    if (!nameChanged || busyAction) return;
    setBusyAction("rename");
    try {
      await runAction("browserProfile.rename", { name: trimmedName });
    } finally {
      setBusyAction(null);
    }
  };

  const trimmedIcon = icon.trim();
  const iconChanged = trimmedIcon !== editableIconValue;

  const saveIcon = async () => {
    if (!iconChanged || busyAction) return;
    setBusyAction("icon");
    try {
      if (trimmedIcon) await runAction("browserProfile.setIcon", { icon: trimmedIcon });
      else await runAction("browserProfile.clearIcon");
    } finally {
      setBusyAction(null);
    }
  };

  const setAsDefault = async () => {
    if (profile.is_default || busyAction) return;
    setConfirmingDelete(false);
    setBusyAction("default");
    setRowError(null);
    try {
      const error = await store.setDefaultBrowserProfile(profile.id);
      if (error) setRowError(error);
    } finally {
      setBusyAction(null);
    }
  };

  const confirmDelete = async () => {
    if (!deletable || busyAction) return;
    setBusyAction("delete");
    setRowError(null);
    try {
      const error = await store.deleteBrowserProfile(profile.id);
      if (error) setRowError(error);
      else setConfirmingDelete(false);
    } finally {
      setBusyAction(null);
    }
  };

  return (
    <div className="host-form bp-editor">
      <div className="host-field bp-field">
        <label className="row-help" htmlFor={`bp-name-${profile.id}`}>
          {t("settingsWindow.profileName")}
        </label>
        <div className="bp-inline-input">
          <Input
            id={`bp-name-${profile.id}`}
            className="field"
            aria-label={t("settingsWindow.profileName")}
            value={name}
            maxLength={64}
            onChange={(event) => setNameDraft({ for: profile.name, value: event.target.value })}
            onKeyDown={(event) => {
              if (event.key === "Enter" && nameChanged) void saveRename();
              if (event.key === "Escape") setNameDraft({ for: profile.name, value: profile.name });
            }}
          />
          <Button
            type="button"
            className="button"
            data-rename-save=""
            disabled={!nameChanged || busyAction !== null}
            onClick={() => void saveRename()}
          >
            Save
          </Button>
        </div>
      </div>

      <div className="host-field bp-field">
        <span className="row-help">{t("settingsWindow.profileColor")}</span>
        <span className="host-swatches">
          {colors.map((color) => (
            <button
              type="button"
              key={color.name}
              className="host-swatch"
              aria-label={color.name}
              aria-pressed={profile.color === color.name}
              style={{ background: color.swatch }}
              onClick={() => void runAction("browserProfile.setColor", { color: color.name })}
            />
          ))}
          <button
            type="button"
            className="host-swatch host-swatch-clear"
            aria-label={t("settingsWindow.reset")}
            aria-pressed={profile.color == null}
            onClick={() => void runAction("browserProfile.clearColor")}
          />
        </span>
      </div>

      <div className="host-field bp-field bp-field-top">
        <label className="row-help" htmlFor={`bp-icon-${profile.id}`}>
          {t("settingsWindow.profileIcon")}
        </label>
        <div className="bp-avatar-controls">
          <div className="bp-icon-presets" role="group" aria-label="Avatar presets">
            <button
              type="button"
              className="bp-icon-preset"
              aria-label="Use initial"
              aria-pressed={profile.icon == null}
              data-icon-preset="initial"
              onClick={() => void runAction("browserProfile.clearIcon")}
            >
              {graphemePrefix(profile.name, 1).toUpperCase() || "?"}
            </button>
            {AVATAR_PRESETS.map((preset) => (
              <button
                type="button"
                key={preset.symbol}
                className="bp-icon-preset"
                aria-label={preset.label}
                aria-pressed={profile.icon === preset.symbol}
                data-icon-preset={preset.symbol}
                onClick={() => void runAction("browserProfile.setIcon", { icon: preset.symbol })}
              >
                <SymbolGlyph symbol={preset.symbol} size={14} />
              </button>
            ))}
          </div>
          <div className="bp-inline-input">
            <Input
              id={`bp-icon-${profile.id}`}
              className="field bp-icon-input"
              aria-label={t("settingsWindow.profileIcon")}
              placeholder={hasAssetIcon ? "Custom image icon" : "Emoji or SF Symbol"}
              value={icon}
              onChange={(event) => setIconDraft({ for: editableIconValue, value: event.target.value })}
              onKeyDown={(event) => {
                if (event.key === "Enter" && iconChanged) void saveIcon();
              }}
            />
            <Button
              type="button"
              className="button"
              data-icon-save=""
              disabled={!iconChanged || busyAction !== null}
              onClick={() => void saveIcon()}
            >
              Apply
            </Button>
            <Button
              type="button"
              className="button"
              data-icon-picker=""
              onClick={() => void runAction("browserProfile.setIcon")}
            >
              Choose…
            </Button>
          </div>
        </div>
      </div>

      {stats && stats.sites.length > 0 && (
        <div className="host-field bp-field bp-field-top" data-profile-sites="">
          <span className="row-help">Signed-in sites</span>
          <div className="bp-sites-wrap">
            {stats.sites.map((site) => (
              <span key={site} className="bp-site-tag">
                {site}
              </span>
            ))}
            {stats.site_count > stats.sites.length && (
              <span className="row-help bp-sites-more">+{stats.site_count - stats.sites.length} more</span>
            )}
          </div>
        </div>
      )}

      <ClearBrowsingData target={target} />

      {rowError && (
        <div className="row-error" role="alert" data-profile-error="">
          {rowError}
        </div>
      )}

      <div className="bp-editor-footer">
        <div className="bp-editor-footer-left">
          {profile.is_default ? (
            <span className="row-help bp-default-note">Default for new tabs</span>
          ) : (
            <Button
              type="button"
              className="button"
              data-set-default=""
              disabled={busyAction !== null}
              onClick={() => void setAsDefault()}
            >
              Set as Default
            </Button>
          )}
          <Button
            type="button"
            className="button"
            onClick={() => void runAction("browserProfile.manageExtensions")}
          >
            {t("action.browserProfile.manageExtensions").replace(/…$/, "")}
          </Button>
        </div>
        {deletable && !confirmingDelete && (
          <Button
            danger
            type="button"
            className="button danger"
            data-delete-profile=""
            disabled={busyAction !== null}
            onClick={() => {
              setRowError(null);
              setConfirmingDelete(true);
            }}
          >
            {t("settingsWindow.deleteProfile")}
          </Button>
        )}
      </div>

      {deletable && confirmingDelete && (
        <div className="bp-delete-confirm" role="alert" data-delete-confirm="">
          <div className="bp-delete-confirm-text">
            Delete “{profile.name}” and its cookies, logins, history, and extensions? Open tabs move to{" "}
            {defaultProfileName}.
          </div>
          <div className="bp-delete-confirm-actions">
            <Button
              type="button"
              className="button"
              data-delete-cancel=""
              disabled={busyAction !== null}
              onClick={() => setConfirmingDelete(false)}
            >
              Cancel
            </Button>
            <Button
              danger
              type="button"
              className="button danger"
              data-delete-confirm-button=""
              disabled={busyAction !== null}
              onClick={() => void confirmDelete()}
            >
              Delete Profile
            </Button>
          </div>
        </div>
      )}
    </div>
  );
}

/**
 * A profile's Clear Browsing Data (cx-d0d.23, Chrome's): a time range (the last hour first) and
 * the kinds to clear, inline in the profile's row, never a sheet. Runs the profile's
 * `browserProfile.clearBrowsingData`, the action the palette, the CLI and MCP run.
 */
function ClearBrowsingData({ target }: { target: string }) {
  const store = useStore();
  const queryClient = useQueryClient();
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
    if (kinds.cookies) {
      void queryClient.invalidateQueries({ queryKey: BROWSER_PROFILE_STATS_KEY });
    }
  };

  return (
    <div className="host-field bp-field" data-clear-browsing-data="">
      <span className="row-help">{title}</span>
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
      {CLEAR_KINDS.map((kind) => (
        <label key={kind} className="row-help">
          <input
            type="checkbox"
            name={kind}
            aria-label={t(`argument.browsingData.${kind}`)}
            checked={kinds[kind]}
            onChange={(event) => {
              setCleared(false);
              setKinds({ ...kinds, [kind]: event.currentTarget.checked });
            }}
          />{" "}
          {t(`argument.browsingData.${kind}`)}
        </label>
      ))}
      <span className="host-actions">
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
      </span>
      {error && (
        <output className="row-error clear-browsing-data-error" data-clear-error="" role="alert">
          {t(
            error.code === "cmux.browser.clear_refused"
              ? "settingsWindow.browsingDataClearRefused"
              : "settingsWindow.browsingDataClearFailed",
          )}
        </output>
      )}
    </div>
  );
}
