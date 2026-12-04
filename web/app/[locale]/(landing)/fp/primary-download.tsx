"use client";

import { useEffect, useState } from "react";
import {
  ctaButtonBase,
  ctaButtonDefaultSize,
  ctaButtonStyle,
} from "@/app/[locale]/components/cta-styles";
import {
  detectPreviewVisitor,
  pickPreviewDownloads,
  type PreviewVisitor,
  type PreviewVisitorHints,
} from "@/app/lib/preview-builds";

export type PrimaryDownloadFile = {
  system: string;
  arch: string;
  kind: string;
  url: string;
  /** The button text, for example "Download for Windows (x64, .exe)". */
  label: string;
  /** The file name and size under the button. */
  detail: string;
};

type UserAgentData = {
  platform?: string;
  getHighEntropyValues?: (hints: string[]) => Promise<{ architecture?: string; bitness?: string }>;
};

async function readVisitor(): Promise<PreviewVisitor> {
  const data = (navigator as Navigator & { userAgentData?: UserAgentData }).userAgentData;
  const hints: PreviewVisitorHints = {
    userAgent: navigator.userAgent,
    platform: data?.platform,
    maxTouchPoints: navigator.maxTouchPoints,
  };
  try {
    const values = await data?.getHighEntropyValues?.(["architecture", "bitness"]);
    hints.architecture = values?.architecture;
    hints.bitness = values?.bitness;
  } catch {
    // A browser may refuse high-entropy hints; the user agent still applies.
  }
  return detectPreviewVisitor(hints);
}

/**
 * The download button for the visitor's own system and CPU. It needs script
 * (the server never sees which computer asks); without it, or when nothing
 * fits, the table below still lists every file.
 */
export function PrimaryDownload({
  downloads,
  pickBelow,
}: {
  downloads: readonly PrimaryDownloadFile[];
  pickBelow: string;
}) {
  const [picked, setPicked] = useState<PrimaryDownloadFile[] | null>(null);

  useEffect(() => {
    let current = true;
    void readVisitor().then((visitor) => {
      if (current) setPicked(pickPreviewDownloads(downloads, visitor));
    });
    return () => {
      current = false;
    };
  }, [downloads]);

  if (!picked) return null;
  if (picked.length === 0) {
    return <p className="mt-6 text-[15px] text-muted">{pickBelow}</p>;
  }
  return (
    <div className="mt-6 flex flex-wrap gap-4" data-preview-primary>
      {picked.map((file) => (
        <div key={file.url} className="flex flex-col gap-1.5">
          <a
            href={file.url}
            className={`${ctaButtonBase} ${ctaButtonDefaultSize} self-start`}
            style={ctaButtonStyle}
          >
            <DownloadIcon />
            {file.label}
          </a>
          <span className="pl-1 text-xs text-muted">{file.detail}</span>
        </div>
      ))}
    </div>
  );
}

function DownloadIcon() {
  return (
    <svg
      width="18"
      height="18"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="2"
      strokeLinecap="round"
      strokeLinejoin="round"
      className="shrink-0"
      aria-hidden="true"
    >
      <path d="M12 3v12" />
      <path d="m7 10 5 5 5-5" />
      <path d="M5 21h14" />
    </svg>
  );
}
