"use client";

import { useEffect, useState } from "react";
import { DEFAULT_MAC_DOWNLOAD_ARCH, type MacDownloadArch } from "../../lib/download";
import { detectClientMacArch } from "../../lib/mac-arch";

/**
 * Resolves the visitor's Mac architecture after hydration so SSR always renders
 * Apple Silicon (arm64) without hydration mismatches, then switches to Intel
 * (x86_64) automatically on Intel Macs.
 */
export function useDetectedMacArch(): MacDownloadArch {
  const [arch, setArch] = useState<MacDownloadArch>(DEFAULT_MAC_DOWNLOAD_ARCH);

  useEffect(() => {
    let active = true;
    void detectClientMacArch().then((detected) => {
      if (active) setArch(detected);
    });
    return () => {
      active = false;
    };
  }, []);

  return arch;
}
