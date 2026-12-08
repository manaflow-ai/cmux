// Settings > Browser Profiles: dedicated profile manager with inline creation flow (live avatar
// preview, name, color swatches, curated visual icon picker), open-tab counts, quick new-tab
// launch, and full per-profile editing.
import { useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { Input } from "../../../ui/Input";
import { useSettingsState, useStore } from "../context";
import type { BrowserProfile, HostLists } from "../ops";
import { t } from "../strings";
import { ProfileAvatar, ProfileColorSwatches, ProfileIconGrid } from "./BrowserProfileAvatar";
import { BrowserProfileEditor } from "./BrowserProfileEditor";
import "./browserProfiles.css";

function nextDistinctColor(profiles: BrowserProfile[], colors: HostLists["profile_colors"]): string | null {
  const used = new Set(profiles.map((p) => p.color).filter((c): c is string => Boolean(c)));
  const unused = colors.find((c) => !used.has(c.name));
  return unused?.name ?? colors[profiles.length % Math.max(1, colors.length)]?.name ?? null;
}

export function BrowserProfilesCard() {
  const { host } = useSettingsState();
  const [expanded, setExpanded] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);

  if (!host) return null;
  const profiles = host.browser_profiles;

  return (
    <div className="bp-page" data-card="browserProfiles">
      <div className="bp-header">
        <p className="bp-intro">
          Keep cookies, logins, extensions, and history separate across accounts.
        </p>
        {!creating && (
          <Button
            type="button"
            primary
            className="button"
            data-new-profile=""
            onClick={() => setCreating(true)}
          >
            {t("settingsWindow.newBrowserProfile")}
          </Button>
        )}
      </div>

      {creating && (
        <CreateProfileCard
          defaultName={`Profile ${profiles.length + 1}`}
          initialColor={nextDistinctColor(profiles, host.profile_colors)}
          colors={host.profile_colors}
          onDone={() => setCreating(false)}
        />
      )}

      <section className="group">
        <h3 className="group-title">{t("settingsWindow.browserProfiles")}</h3>
        <div className="rows">
          {profiles.map((profile) => (
            <ProfileListRow
              key={profile.id}
              profile={profile}
              colors={host.profile_colors}
              expanded={expanded === profile.id}
              onToggle={() => setExpanded(expanded === profile.id ? null : profile.id)}
            />
          ))}
        </div>
      </section>
    </div>
  );
}

function CreateProfileCard({
  defaultName,
  initialColor,
  colors,
  onDone,
}: {
  defaultName: string;
  initialColor: string | null;
  colors: HostLists["profile_colors"];
  onDone: () => void;
}) {
  const store = useStore();
  const [name, setName] = useState(defaultName);
  const [color, setColor] = useState<string | null>(initialColor);
  const [icon, setIcon] = useState<string | null>(null);
  const inputRef = useRef<HTMLInputElement | null>(null);

  const trimmed = name.trim();
  const validName = trimmed.length > 0 && trimmed.length <= 64;
  const fill = colors.find((c) => c.name === color)?.fill;

  const submit = () => {
    if (!validName) return;
    // Pass explicit empty string when user selects "None" so the host preserves neutral instead of auto-picking a color.
    const args: Record<string, unknown> = { name: trimmed, color: color ?? "" };
    if (icon) args.icon = icon;
    void store.runAction("browserProfile.new", args);
    onDone();
  };

  return (
    <div
      className="bp-create-card"
      data-create-profile-form=""
      onKeyDown={(event) => {
        if (event.key === "Escape") onDone();
      }}
    >
      <div className="bp-create-head">
        <h3 className="bp-create-title">New Profile</h3>
      </div>

      <div className="bp-identity-row">
        <ProfileAvatar name={trimmed || defaultName} icon={icon} fill={fill} size="lg" />
        <div className="bp-name-col">
          <label className="bp-label" htmlFor="bp-create-name">
            {t("settingsWindow.profileName")}
          </label>
          <Input
            id="bp-create-name"
            ref={(el) => {
              if (el && inputRef.current !== el) {
                inputRef.current = el;
                el.focus();
                el.select();
              }
            }}
            className="field"
            aria-label={t("settingsWindow.profileName")}
            placeholder={defaultName}
            maxLength={64}
            value={name}
            onChange={(event) => setName(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") submit();
            }}
          />
        </div>
      </div>

      <div className="bp-section">
        <span className="bp-label">{t("settingsWindow.profileColor")}</span>
        <ProfileColorSwatches colors={colors} selected={color} onSelect={setColor} />
      </div>

      <div className="bp-section">
        <span className="bp-label">{t("settingsWindow.profileIcon")}</span>
        <ProfileIconGrid name={trimmed || defaultName} selected={icon} onSelect={setIcon} />
      </div>

      <div className="bp-footer-actions">
        <Button type="button" className="button" onClick={onDone}>
          Cancel
        </Button>
        <Button
          type="button"
          primary
          className="button"
          data-create-profile-submit=""
          disabled={!validName}
          onClick={submit}
        >
          Create Profile
        </Button>
      </div>
    </div>
  );
}

function ProfileListRow({
  profile,
  colors,
  expanded,
  onToggle,
}: {
  profile: BrowserProfile;
  colors: HostLists["profile_colors"];
  expanded: boolean;
  onToggle: () => void;
}) {
  const store = useStore();
  const fill = colors.find((c) => c.name === profile.color)?.fill;

  const metaParts: string[] = [];
  if (typeof profile.open_tabs === "number" && profile.open_tabs > 0) {
    metaParts.push(profile.open_tabs === 1 ? "1 open tab" : `${profile.open_tabs} open tabs`);
  }
  if (profile.source) metaParts.push(profile.source);
  if (profile.proxy) metaParts.push(`Proxy · ${profile.proxy.scheme}`);
  const meta = metaParts.join(" · ");

  return (
    <div className="row bp-row" data-profile={profile.id}>
      <div className="bp-row-bar">
        <button
          type="button"
          className="bp-row-toggle host-toggle"
          aria-expanded={expanded}
          onClick={onToggle}
        >
          <ProfileAvatar name={profile.name} icon={profile.icon} fill={fill} size="sm" hostAvatarClass />
          <span className="bp-row-text">
            <span className="bp-row-title-line">
              <span className="bp-row-name">{profile.name}</span>
              {profile.is_default && <span className="bp-default-tag">Default</span>}
            </span>
            {meta && <span className="bp-row-meta">{meta}</span>}
          </span>
        </button>
        <div className="bp-row-trailing">
          <Button
            type="button"
            className="button"
            data-open-profile-tab=""
            onClick={() => void store.runAction("browserProfile.newTab", { browserProfile: profile.id })}
          >
            New Tab
          </Button>
          <span className="bp-chevron" data-open={expanded || undefined} aria-hidden="true">
            <svg width="12" height="12" viewBox="0 0 12 12" fill="none">
              <path
                d="M4.5 2.5L8 6L4.5 9.5"
                stroke="currentColor"
                strokeWidth="1.5"
                strokeLinecap="round"
                strokeLinejoin="round"
              />
            </svg>
          </span>
        </div>
      </div>
      {expanded && <BrowserProfileEditor profile={profile} colors={colors} />}
    </div>
  );
}
