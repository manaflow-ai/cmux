import type { ReactNode } from "react";

export type EmptyCalloutIcon = "devices" | "models" | "cloud" | "token" | "key" | "phone" | "link" | "download";

function CalloutGlyph({ icon }: { icon: EmptyCalloutIcon }) {
  switch (icon) {
    case "devices":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <rect x="2.25" y="3.5" width="13.5" height="9" rx="1.75" />
          <path d="M1.25 14.5h15.5" />
        </svg>
      );
    case "models":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <path d="M9 2.25 14.75 5.5 9 8.75 3.25 5.5 9 2.25Z" />
          <path d="M3.25 9 9 12.25 14.75 9" />
          <path d="M3.25 12.5 9 15.75 14.75 12.5" />
        </svg>
      );
    case "cloud":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <path d="M5.25 14h8a3 3 0 0 0 .35-5.98 4.25 4.25 0 0 0-8.15-1.1A2.75 2.75 0 0 0 5.25 14Z" />
        </svg>
      );
    case "token":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <circle cx="6.25" cy="9" r="3" />
          <path d="M9.25 9h6.5" />
          <path d="M13.25 9v2.25" />
          <path d="M15.25 9v1.5" />
        </svg>
      );
    case "key":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <rect x="3.5" y="8" width="11" height="7.5" rx="2" />
          <path d="M6 8V5.75a3 3 0 0 1 6 0V8" />
          <circle cx="9" cy="11.75" r="0.9" fill="currentColor" stroke="none" />
        </svg>
      );
    case "phone":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <rect x="5" y="2.25" width="8" height="13.5" rx="1.75" />
          <path d="M8 13.25h2" />
        </svg>
      );
    case "link":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <path d="M7.5 10.5a3.25 3.25 0 0 0 4.6 0l2.1-2.1a3.25 3.25 0 0 0-4.6-4.6l-1.1 1.1" />
          <path d="M10.5 7.5a3.25 3.25 0 0 0-4.6 0l-2.1 2.1a3.25 3.25 0 0 0 4.6 4.6l1.1-1.1" />
        </svg>
      );
    case "download":
      return (
        <svg
          viewBox="0 0 18 18"
          width="20"
          height="20"
          fill="none"
          stroke="currentColor"
          strokeWidth="1.45"
          strokeLinecap="round"
          strokeLinejoin="round"
          aria-hidden="true"
        >
          <path d="M9 3v8m0 0-3-3m3 3 3-3M3.5 12v1.75A1.5 1.5 0 0 0 5 15.25h8a1.5 1.5 0 0 0 1.5-1.5V12" />
        </svg>
      );
  }
}

export function EmptyCallout({
  icon,
  title,
  body,
  hint,
  action,
  bodyAttr,
}: {
  icon: EmptyCalloutIcon;
  title?: ReactNode;
  body: ReactNode;
  hint?: ReactNode;
  action?: ReactNode;
  bodyAttr?: Record<string, string | undefined>;
}) {
  return (
    <div className="empty-callout">
      <span className="empty-callout-icon" aria-hidden="true">
        <CalloutGlyph icon={icon} />
      </span>
      <div className="empty-callout-copy">
        {title && <div className="empty-callout-title">{title}</div>}
        <div className={title ? "empty-callout-body" : "empty-callout-primary"} {...bodyAttr}>
          {body}
        </div>
        {hint && <div className="empty-callout-hint">{hint}</div>}
      </div>
      {action && <div className="empty-callout-action">{action}</div>}
    </div>
  );
}
