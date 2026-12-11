"use client";

import { useId, useRef, useState } from "react";
import { XMark } from "./brand-marks";

function VerifiedBadge({ size = 13 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 22 22" fill="none" aria-hidden="true" className="x-ver-svg">
      <path
        d="M20.396 11c-.018-.646-.215-1.275-.57-1.816-.354-.54-.852-.972-1.438-1.246.223-.607.27-1.264.14-1.897-.131-.634-.437-1.218-.882-1.687-.47-.445-1.053-.75-1.687-.882-.633-.13-1.29-.083-1.897.14-.273-.587-.704-1.086-1.245-1.44S11.647 1.62 11 1.604c-.646.017-1.273.213-1.813.568s-.969.854-1.24 1.44c-.608-.223-1.267-.272-1.902-.14-.635.13-1.22.436-1.69.882-.445.47-.749 1.055-.878 1.688-.13.633-.08 1.29.144 1.896-.587.274-1.087.705-1.443 1.245-.356.54-.555 1.17-.574 1.817.02.647.218 1.276.574 1.817.356.54.856.972 1.443 1.245-.224.606-.274 1.263-.144 1.896.13.634.433 1.218.877 1.688.47.443 1.054.747 1.687.878.633.132 1.29.084 1.897-.136.274.586.705 1.084 1.246 1.439.54.354 1.17.551 1.816.569.647-.016 1.276-.213 1.817-.567s.972-.854 1.245-1.44c.604.239 1.266.296 1.903.164.636-.132 1.22-.447 1.68-.907.46-.46.776-1.044.908-1.681s.075-1.299-.165-1.903c.586-.274 1.084-.705 1.439-1.246.354-.54.551-1.17.569-1.816Z"
        fill="#1d9bf0"
      />
      <path d="M9.662 14.85l-3.429-3.428 1.293-1.302 2.072 2.072 4.4-4.794 1.347 1.246z" fill="#fff" />
    </svg>
  );
}

function PortraitAvatar({
  size = 30,
  bgTop,
  bgBottom,
  skin,
  hair,
  shirt,
}: {
  size?: number;
  bgTop: string;
  bgBottom: string;
  skin: string;
  hair: string;
  shirt: string;
}) {
  const uid = useId();
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 36 36"
      className="x-portrait-av"
      aria-hidden="true"
    >
      <defs>
        <linearGradient id={`${uid}-bg`} x1="0" y1="0" x2="1" y2="1">
          <stop offset="0%" stopColor={bgTop} />
          <stop offset="100%" stopColor={bgBottom} />
        </linearGradient>
      </defs>
      <circle cx="18" cy="18" r="18" fill={`url(#${uid}-bg)`} />
      <path d="M5.5 34.5c2-6.5 6.8-9.5 12.5-9.5s10.5 3 12.5 9.5" fill={shirt} />
      <circle cx="18" cy="15.5" r="6.3" fill={skin} />
      <path d="M11.6 15.2c0-4.4 2.8-7.4 6.5-7.4 3.6 0 6.3 2.8 6.3 7.2-.9-2.2-2.7-3.4-6.2-3.4-3.2 0-5.4 1.1-6.6 3.6Z" fill={hair} />
    </svg>
  );
}

function CmuxTwitterAvatar({ size = 28 }: { size?: number }) {
  const uid = useId();
  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 256 256"
      className="x-portrait-av"
      aria-hidden="true"
    >
      <defs>
        <linearGradient id={`${uid}-x-cmux`} x1="86" y1="64" x2="180" y2="184" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#12c7f5" />
          <stop offset="0.52" stopColor="#2d8cff" />
          <stop offset="1" stopColor="#6c5cff" />
        </linearGradient>
      </defs>
      <circle cx="128" cy="128" r="128" fill="#ffffff" />
      <path d="M90 64 L182 128 L90 192 L90 151 L139 128 L90 105 Z" fill={`url(#${uid}-x-cmux)`} />
    </svg>
  );
}

function GrokSlashIcon({ size = 16 }: { size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" aria-hidden="true">
      <circle cx="12" cy="12" r="6.6" />
      <path d="M4.2 19.8 19.8 4.2" strokeLinecap="round" />
    </svg>
  );
}

/** Authentic X engagement row matched to 8.24.48 PM: official paths + color-coded circular hovers. */
function XEngagementRow({
  replies,
  reposts,
  likes,
  views,
}: {
  replies: number;
  reposts: number;
  likes: number;
  views: string;
}) {
  const [liked, setLiked] = useState(false);
  const [reposted, setReposted] = useState(false);
  const [saved, setSaved] = useState(false);

  const fmt = (n: number) => (n >= 1000 ? `${(n / 1000).toFixed(1)}K` : String(n));

  return (
    <div className="x-eng-row">
      <button type="button" className="x-eng-btn is-reply" aria-label={`Reply (${replies})`}>
        <span className="x-eng-ring">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M1.751 10c0-4.42 3.584-8 8.005-8h4.366c4.49 0 8.129 3.64 8.129 8.13 0 2.96-1.607 5.68-4.196 7.11l-8.054 4.46v-3.69h-.067c-4.49.1-8.183-3.51-8.183-8.01zm8.005-6c-3.317 0-6.005 2.69-6.005 6 0 3.37 2.77 6.08 6.138 6.01l.351-.01h1.761v2.3l5.087-2.81c1.951-1.08 3.163-3.13 3.163-5.36 0-3.39-2.744-6.13-6.129-6.13H9.756z" />
          </svg>
        </span>
        <span>{fmt(replies)}</span>
      </button>

      <button
        type="button"
        className={`x-eng-btn is-repost${reposted ? " on" : ""}`}
        aria-label={`Repost (${reposts + Number(reposted)})`}
        aria-pressed={reposted}
        onClick={() => setReposted((v) => !v)}
      >
        <span className="x-eng-ring">
          <svg width="14.5" height="14.5" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M4.5 3.88l4.432 4.14-1.364 1.46L5.5 7.55V16c0 1.1.896 2 2 2H13v2H7.5c-2.209 0-4-1.79-4-4V7.55L1.432 9.48.068 8.02 4.5 3.88zM16.5 6H11V4h5.5c2.209 0 4 1.79 4 4v8.45l2.068-1.93 1.364 1.46-4.432 4.14-4.432-4.14 1.364-1.46 2.068 1.93V8c0-1.1-.896-2-2-2z" />
          </svg>
        </span>
        <span>{fmt(reposts + Number(reposted))}</span>
      </button>

      <button
        type="button"
        className={`x-eng-btn is-like${liked ? " on" : ""}`}
        aria-label={`Like (${likes + Number(liked)})`}
        aria-pressed={liked}
        onClick={() => setLiked((v) => !v)}
      >
        <span className="x-eng-ring">
          {liked ? (
            <svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M20.884 13.19c-1.351 2.48-4.001 5.12-8.379 7.67l-.503.3-.504-.3c-4.379-2.55-7.029-5.19-8.382-7.67-1.36-2.5-1.41-4.86-.514-6.67.887-1.79 2.647-2.91 4.601-3.01 1.651-.09 3.368.56 4.798 2.01 1.429-1.45 3.146-2.1 4.796-2.01 1.954.1 3.714 1.22 4.601 3.01.896 1.81.846 4.17-.514 6.67z" />
            </svg>
          ) : (
            <svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M16.697 5.5c-1.222-.06-2.679.51-3.89 2.16l-.805 1.09-.806-1.09C9.984 6.01 8.526 5.44 7.304 5.5c-1.243.07-2.349.78-2.91 1.91-.552 1.12-.633 2.78.479 4.82 1.074 1.97 3.257 4.27 7.129 6.61 3.87-2.34 6.052-4.64 7.126-6.61 1.111-2.04 1.03-3.7.477-4.82-.561-1.13-1.666-1.84-2.908-1.91zm4.187 7.69c-1.351 2.48-4.001 5.12-8.379 7.67l-.503.3-.504-.3c-4.379-2.55-7.029-5.19-8.382-7.67-1.36-2.5-1.41-4.86-.514-6.67.887-1.79 2.647-2.91 4.601-3.01 1.651-.09 3.368.56 4.798 2.01 1.429-1.45 3.146-2.1 4.796-2.01 1.954.1 3.714 1.22 4.601 3.01.896 1.81.846 4.17-.514 6.67z" />
            </svg>
          )}
        </span>
        <span>{fmt(likes + Number(liked))}</span>
      </button>

      <button type="button" className="x-eng-btn is-views" aria-label={`Views (${views})`}>
        <span className="x-eng-ring">
          <svg width="14" height="14" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <path d="M8.75 21V3h2v18h-2zM18 21V8.5h2V21h-2zM4 21l.004-10h2L6 21H4zm9.248 0v-7h2v7h-2z" />
          </svg>
        </span>
        <span>{views}</span>
      </button>

      <span className="x-eng-end">
        <button
          type="button"
          className={`x-eng-btn is-bookmark${saved ? " on" : ""}`}
          aria-label={saved ? "Remove bookmark" : "Bookmark"}
          aria-pressed={saved}
          onClick={() => setSaved((v) => !v)}
        >
          <span className="x-eng-ring">
            {saved ? (
              <svg width="13.5" height="13.5" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M4 4.5C4 3.12 5.119 2 6.5 2h11C18.881 2 20 3.12 20 4.5v18.44l-8-5.71-8 5.71V4.5z" />
              </svg>
            ) : (
              <svg width="13.5" height="13.5" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
                <path d="M4 4.5C4 3.12 5.119 2 6.5 2h11C18.881 2 20 3.12 20 4.5v18.44l-8-5.71-8 5.71V4.5zM6.5 4c-.276 0-.5.22-.5.5v14.56l6-4.29 6 4.29V4.5c0-.28-.224-.5-.5-.5h-11z" />
              </svg>
            )}
          </span>
        </button>

        <button type="button" className="x-eng-btn is-share" aria-label="Share post">
          <span className="x-eng-ring">
            <svg width="13.5" height="13.5" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
              <path d="M12 2.59l5.7 5.7-1.41 1.42L13 6.41V16h-2V6.41l-3.3 3.3-1.41-1.42L12 2.59zM21 15l-.02 3.51c0 1.38-1.12 2.49-2.5 2.49H5.5C4.11 21 3 19.88 3 18.5V15h2v3.5c0 .28.22.5.5.5h12.98c.28 0 .5-.22.5-.5L19 15h2z" />
            </svg>
          </span>
        </button>
      </span>
    </div>
  );
}

/** Authentic 7-icon X composer toolbar matched to 8.25.09 PM. */
function XComposerToolbar() {
  return (
    <div className="x-compose-icons">
      <button type="button" className="x-comp-ic-btn" aria-label="Add photos or video">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M3 5.5C3 4.119 4.119 3 5.5 3h13C19.881 3 21 4.119 21 5.5v13c0 1.381-1.119 2.5-2.5 2.5h-13C4.119 21 3 19.881 3 18.5v-13zM5.5 5c-.276 0-.5.224-.5.5v9.086l3-3 3 3 5-5 3 3V5.5c0-.276-.224-.5-.5-.5h-13zM19 15.414l-3-3-5 5-3-3-3 3V18.5c0 .276.224.5.5.5h13c.276 0 .5-.224.5-.5v-3.086zM9.75 7C8.784 7 8 7.784 8 8.75s.784 1.75 1.75 1.75 1.75-.784 1.75-1.75S10.716 7 9.75 7z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Add a GIF">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M3 5.5C3 4.119 4.12 3 5.5 3h13C19.88 3 21 4.119 21 5.5v13c0 1.381-1.12 2.5-2.5 2.5h-13C4.12 21 3 19.881 3 18.5v-13zM5.5 5c-.28 0-.5.224-.5.5v13c0 .276.22.5.5.5h13c.28 0 .5-.224.5-.5v-13c0-.276-.22-.5-.5-.5h-13zM18 10.711V9.25h-3.74v5.5h1.44v-1.719h1.7V11.57h-1.7v-.859H18zM11.79 9.25h1.44v5.5h-1.44v-5.5zm-3.07 1.375c.34 0 .77.172 1.02.43l1.03-.86c-.51-.601-1.28-.945-2.05-.945C7.19 9.25 6 10.453 6 12s1.19 2.75 2.72 2.75c.85 0 1.54-.344 2.05-.945v-2.149H8.38v1.032H9.4v.515c-.17.086-.42.172-.68.172-.76 0-1.36-.602-1.36-1.375 0-.688.6-1.375 1.36-1.375z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Add poll">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M6.5 7.5a2 2 0 1 1 0 4 2 2 0 0 1 0-4zm0-2a4 4 0 1 0 0 8 4 4 0 0 0 0-8zm4.5 3h10v2H11v-2zm-4.5 7a2 2 0 1 1 0 4 2 2 0 0 1 0-4zm0-2a4 4 0 1 0 0 8 4 4 0 0 0 0-8zm4.5 3h10v2H11v-2z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Add emoji">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M8 9.5C8 8.119 8.672 7 9.5 7S11 8.119 11 9.5 10.328 12 9.5 12 8 10.881 8 9.5zm6.5 2.5c.828 0 1.5-1.119 1.5-2.5S15.328 7 14.5 7 13 8.119 13 9.5s.672 2.5 1.5 2.5zM12 16c-2.224 0-3.021-2.227-3.051-2.316l-1.897.633c.05.15 1.271 3.684 4.949 3.684s4.898-3.533 4.949-3.684l-1.896-.638c-.033.095-.83 2.322-3.053 2.322zm10.25-4.001c0 5.652-4.598 10.25-10.25 10.25S1.75 17.652 1.75 12 6.348 1.75 12 1.75 22.25 6.348 22.25 12zm-2 0c0-4.549-3.701-8.25-8.25-8.25S3.75 7.451 3.75 12s3.701 8.25 8.25 8.25 8.25-3.701 8.25-8.25z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Schedule post">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M6 3V2h2v1h6V2h2v1h1.5C18.88 3 20 4.119 20 5.5v2h-2v-2c0-.276-.22-.5-.5-.5H16v1h-2V5H8v1H6V5H4.5c-.28 0-.5.224-.5.5v12c0 .276.22.5.5.5h3v2h-3C3.12 20 2 18.881 2 17.5v-12C2 4.119 3.12 3 4.5 3H6zm9.5 8c-2.49 0-4.5 2.015-4.5 4.5s2.01 4.5 4.5 4.5 4.5-2.015 4.5-4.5-2.01-4.5-4.5-4.5zM9 15.5C9 11.91 11.91 9 15.5 9s6.5 2.91 6.5 6.5-2.91 6.5-6.5 6.5S9 19.09 9 15.5zm5.5-2.5h2v2.086l1.71 1.707-1.42 1.414-2.29-2.293V13z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Tag location">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
          <path d="M12 7c-1.93 0-3.5 1.57-3.5 3.5S10.07 14 12 14s3.5-1.57 3.5-3.5S13.93 7 12 7zm0 5c-.827 0-1.5-.673-1.5-1.5S11.173 9 12 9s1.5.673 1.5 1.5S12.827 12 12 12zm0-10c-4.687 0-8.5 3.813-8.5 8.5 0 5.967 7.621 11.116 7.945 11.332l.555.37.555-.37c.324-.216 7.945-5.365 7.945-11.332C20.5 5.813 16.687 2 12 2zm0 17.77c-1.665-1.241-6.5-5.196-6.5-9.27C5.5 6.916 8.416 4 12 4s6.5 2.916 6.5 6.5c0 4.073-4.835 8.028-6.5 9.27z" />
        </svg>
      </button>

      <button type="button" className="x-comp-ic-btn" aria-label="Add highlight">
        <svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M5 4v16.5" />
          <path d="M5 5h12.5l-2.6 4.2 2.6 4.3H5" />
        </svg>
      </button>
    </div>
  );
}

function XLeftRail({ onCompose }: { onCompose: () => void }) {
  return (
    <nav className="x-rail" aria-label="X navigation">
      <button type="button" className="x-rail-logo" aria-label="X Home">
        <XMark size={17} />
      </button>
      <button type="button" className="x-rail-ic active" aria-label="Home">
        <svg width="16.5" height="16.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinejoin="round" aria-hidden="true">
          <path d="M3.5 10.6 12 3.4l8.5 7.2V20a1 1 0 0 1-1 1H14.5v-5.5a2.5 2.5 0 0 0-5 0V21H4.5a1 1 0 0 1-1-1v-9.4Z" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic" aria-label="Explore">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.9" aria-hidden="true">
          <circle cx="11" cy="11" r="7" />
          <path d="m20 20-3.6-3.6" strokeLinecap="round" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic x-rail-notif" aria-label="Notifications (2 unread)">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" aria-hidden="true">
          <path d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9" strokeLinejoin="round" />
          <path d="M13.73 21a2 2 0 0 1-3.46 0" strokeLinecap="round" />
        </svg>
        <i aria-hidden="true">2</i>
      </button>
      <button type="button" className="x-rail-ic" aria-label="Messages">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" aria-hidden="true">
          <path d="M21 11.5a8.38 8.38 0 0 1-.9 3.8 8.5 8.5 0 0 1-7.6 4.7 8.38 8.38 0 0 1-3.8-.9L3 21l1.9-5.7a8.38 8.38 0 0 1-.9-3.8 8.5 8.5 0 0 1 4.7-7.6 8.38 8.38 0 0 1 3.8-.9h.5a8.48 8.48 0 0 1 8 8v.5z" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic x-rail-extra" aria-label="Calls">
        <svg width="15.5" height="15.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.8 19.8 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.12 4.18 2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72c.13.96.36 1.9.7 2.81a2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45c.91.34 1.85.57 2.81.7A2 2 0 0 1 22 16.92Z" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic" aria-label="Grok">
        <GrokSlashIcon size={16} />
      </button>
      <button type="button" className="x-rail-ic x-rail-extra" aria-label="Premium">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinejoin="round" aria-hidden="true">
          <path d="M12 3l2.1 1.7 2.7-.2 1.1 2.5 2.5 1.1-.2 2.7L21.9 12l-1.7 2.1.2 2.7-2.5 1.1-1.1 2.5-2.7-.2L12 21.9l-2.1-1.7-2.7.2-1.1-2.5-2.5-1.1.2-2.7L2.1 12l1.7-2.1-.2-2.7 2.5-1.1 1.1-2.5 2.7.2L12 3Z" />
          <path d="m9 12.2 2 2 4.2-4.4" strokeLinecap="round" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic" aria-label="Bookmarks">
        <svg width="15.5" height="15.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" strokeLinejoin="round" aria-hidden="true">
          <path d="M19 21l-7-5-7 5V5a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2z" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic x-rail-extra" aria-label="Communities">
        <svg width="15.5" height="15.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M4.5 16.5c-1.5 1.26-2 5-2 5s3.74-.5 5-2c.71-.84.7-2.13-.09-2.91a2.18 2.18 0 0 0-2.91-.09Z" />
          <path d="m12 15-3-3a22 22 0 0 1 2-3.95A12.88 12.88 0 0 1 22 2c0 2.72-.78 7.5-6 11a22.35 22.35 0 0 1-4 2Z" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic x-rail-extra" aria-label="Articles">
        <svg width="15.5" height="15.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V9l-5-6Z" />
          <path d="M9 10h6M9 14h4" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic" aria-label="Profile">
        <svg width="15.5" height="15.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.85" strokeLinecap="round" aria-hidden="true">
          <circle cx="12" cy="8" r="3.8" />
          <path d="M5.2 20c1.4-3.3 4-4.8 6.8-4.8s5.4 1.5 6.8 4.8" />
        </svg>
      </button>
      <button type="button" className="x-rail-ic" aria-label="More">
        <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.8" aria-hidden="true">
          <circle cx="12" cy="12" r="9" />
          <circle cx="8.5" cy="12" r="1" fill="currentColor" stroke="none" />
          <circle cx="12" cy="12" r="1" fill="currentColor" stroke="none" />
          <circle cx="15.5" cy="12" r="1" fill="currentColor" stroke="none" />
        </svg>
      </button>
      <button type="button" className="x-rail-compose" aria-label="New post" onClick={onCompose}>
        <svg width="14.5" height="14.5" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
          <path d="M11 4H6a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-5" />
          <path d="M18.5 3.5a2.1 2.1 0 0 1 3 3L12 16l-4 1 1-4 9.5-9.5Z" />
        </svg>
      </button>
      <button type="button" className="x-rail-me" aria-label="Account menu">
        <CmuxTwitterAvatar size={25} />
      </button>
    </nav>
  );
}

function XRightAside() {
  const [followed, setFollowed] = useState<Record<string, boolean>>({});
  const toggleFollow = (handle: string) =>
    setFollowed((prev) => ({ ...prev, [handle]: !prev[handle] }));

  return (
    <aside className="x-aside" aria-label="Trending and suggestions">
      <label className="x-aside-search">
        <svg width="13" height="13" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" aria-hidden="true">
          <circle cx="11" cy="11" r="7" />
          <path d="m20 20-3.5-3.5" strokeLinecap="round" />
        </svg>
        <input type="text" className="x-aside-search-in" placeholder="Search" aria-label="Search X" />
      </label>

      <div className="x-aside-card">
        <h4>What&apos;s happening</h4>
        <button type="button" className="x-trend">
          <span>Technology · Trending</span>
          <b>Ghostty + Chromium splits</b>
          <i>14.2K posts</i>
        </button>
        <button type="button" className="x-trend">
          <span>Developer Tools · Trending</span>
          <b>GPT-6.1 Sol</b>
          <i>38.6K posts</i>
        </button>
        <button type="button" className="x-trend">
          <span>Design Engineering · Live</span>
          <b>macOS Liquid Glass UI</b>
          <i>8,410 posts</i>
        </button>
      </div>

      <div className="x-aside-card">
        <h4>Who to follow</h4>
        <div className="x-follow-row">
          <PortraitAvatar size={26} bgTop="#2563eb" bgBottom="#1e3a8a" skin="#f1c5a4" hair="#1c1917" shirt="#0f172a" />
          <div>
            <b>Maya Lin</b>
            <span>@mayalin</span>
          </div>
          <button
            type="button"
            className={`x-follow-btn${followed.mayalin ? " is-following" : ""}`}
            aria-pressed={Boolean(followed.mayalin)}
            onClick={() => toggleFollow("mayalin")}
          >
            {followed.mayalin ? "Following" : "Follow"}
          </button>
        </div>
        <div className="x-follow-row">
          <PortraitAvatar size={26} bgTop="#0f766e" bgBottom="#134e4a" skin="#d8a27c" hair="#18181b" shirt="#1f2937" />
          <div>
            <b>Sam Rivera</b>
            <span>@samriv</span>
          </div>
          <button
            type="button"
            className={`x-follow-btn${followed.samriv ? " is-following" : ""}`}
            aria-pressed={Boolean(followed.samriv)}
            onClick={() => toggleFollow("samriv")}
          >
            {followed.samriv ? "Following" : "Follow"}
          </button>
        </div>
      </div>
    </aside>
  );
}

/**
 * Photorealistic X Dark timeline with interactive "What's happening?" composer,
 * authentic official composer and engagement icons (8.24.48 PM & 8.25.09 PM),
 * color-coded circular hovers, and full keyboard accessibility.
 */
export function XHomePage() {
  const [feedTab, setFeedTab] = useState<"for-you" | "following">("for-you");
  const [draft, setDraft] = useState("");
  const composeRef = useRef<HTMLInputElement>(null);

  return (
    <div className="x-page x-v2">
      <XLeftRail onCompose={() => composeRef.current?.focus()} />

      <div className="x-feed">
        <div className="x-tabs" role="tablist" aria-label="Timeline view">
          <button
            type="button"
            role="tab"
            aria-selected={feedTab === "for-you"}
            className={`x-tab${feedTab === "for-you" ? " active" : ""}`}
            onClick={() => setFeedTab("for-you")}
          >
            For you
            <svg width="10" height="10" viewBox="0 0 12 12" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true">
              <path d="M3 4.5 6 7.5 9 4.5" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={feedTab === "following"}
            className={`x-tab${feedTab === "following" ? " active" : ""}`}
            onClick={() => setFeedTab("following")}
          >
            Following
          </button>
        </div>

        <div className="x-compose">
          <CmuxTwitterAvatar size={28} />
          <div className="x-compose-body">
            <input
              ref={composeRef}
              type="text"
              value={draft}
              onChange={(e) => setDraft(e.target.value)}
              placeholder="What's happening?"
              className="x-compose-input"
              aria-label="What's happening?"
            />
            <div className="x-compose-bar">
              <XComposerToolbar />
              <button type="button" className="x-post-btn">
                Post
              </button>
            </div>
          </div>
        </div>

        <article className="x-post">
          <CmuxTwitterAvatar size={28} />
          <div className="x-post-body">
            <div className="x-post-head">
              <button type="button" className="x-author-link">cmux</button>
              <VerifiedBadge size={12.5} />
              <span className="x-handle">@cmux · 4h</span>
              <span className="x-head-right">
                <button type="button" className="x-head-ic-btn" aria-label="Explain with Grok">
                  <GrokSlashIcon size={12.5} />
                </button>
                <button type="button" className="x-head-ic-btn" aria-label="More options">
                  ···
                </button>
              </span>
            </div>
            <div className="x-post-text">
              <p>This is us.</p>
              <p>
                We built one native Mac workspace for Ghostty terminals, full Chromium tabs, and
                parallel coding agents.
              </p>
              <p>
                Zero window juggling across 6 active branches.{" "}
                <button type="button" className="x-show-more">Show more</button>
              </p>
            </div>

            <div className="x-quote-card">
              <div className="x-quote-head">
                <PortraitAvatar size={15} bgTop="#384457" bgBottom="#171d28" skin="#e4ba99" hair="#1c1917" shirt="#334155" />
                <button type="button" className="x-author-link">max</button>
                <VerifiedBadge size={11} />
                <span className="x-handle">@maxhirsch · Dec 5</span>
              </div>
              <div className="x-quote-text">
                New native workspace &ldquo;cmux NEXT&rdquo; just hit #1 on developer tools...
              </div>
              <div className="x-appstore-preview">
                <div className="x-as-top">
                  <span className="x-as-icon">
                    <img src="/next/icon-96.webp" alt="" width={26} height={26} />
                  </span>
                  <div className="x-as-title-col">
                    <b>cmux NEXT</b>
                    <span>Terminals, Browser &amp; Agents</span>
                  </div>
                  <button type="button" className="x-as-get">Get</button>
                </div>
                <div className="x-as-stats">
                  <div>
                    <i>12K RATINGS</i>
                    <span>4.9 ★★★★★</span>
                  </div>
                  <div>
                    <i>CHART</i>
                    <span>#1 Dev Tools</span>
                  </div>
                  <div>
                    <i>PLATFORM</i>
                    <span>macOS Native</span>
                  </div>
                </div>
                <div className="x-as-tiles">
                  <div className="x-as-tile rose">
                    <b>SPLIT EVERYTHING</b>
                    <span>Ghostty + Chromium + Opus</span>
                  </div>
                  <div className="x-as-tile dark">
                    <b>CHIEF AGENTS</b>
                    <span>Spawn workspaces in 1 message</span>
                  </div>
                </div>
              </div>
            </div>

            <XEngagementRow replies={84} reposts={42} likes={1400} views="98K" />
          </div>
        </article>

        <article className="x-post">
          <PortraitAvatar size={28} bgTop="#2563eb" bgBottom="#1e3a8a" skin="#f1c5a4" hair="#1c1917" shirt="#0f172a" />
          <div className="x-post-body">
            <div className="x-post-head">
              <button type="button" className="x-author-link">Maya Lin</button>
              <VerifiedBadge size={12.5} />
              <span className="x-handle">@mayalin · 1h</span>
              <span className="x-head-right">
                <button type="button" className="x-head-ic-btn" aria-label="Explain with Grok">
                  <GrokSlashIcon size={12.5} />
                </button>
                <button type="button" className="x-head-ic-btn" aria-label="More options">
                  ···
                </button>
              </span>
            </div>
            <div className="x-post-text">
              <p>
                Asking Chief to spin up a read-only Astra agent while reviewing PRs right beside my
                terminal diff is genuinely hard to go back from.
              </p>
            </div>
            <XEngagementRow replies={19} reposts={11} likes={312} views="14.2K" />
          </div>
        </article>
      </div>

      <XRightAside />
    </div>
  );
}
