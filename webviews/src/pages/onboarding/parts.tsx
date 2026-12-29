// Shared pieces of the onboarding steps: the page context (strings and store), a host image, and
// whether the webview is online.
import { createContext, useContext, useSyncExternalStore, type CSSProperties } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { Strings } from "../shared/i18n";
import type { HostImage } from "./ops";
import type { OnboardingStore } from "./store";

export interface OnboardingContextValue {
  strings: Strings;
  store: OnboardingStore;
}

export const OnboardingContext = createContext<OnboardingContextValue | null>(null);

export function useOnboarding(): OnboardingContextValue {
  const value = useContext(OnboardingContext);
  if (!value) throw new Error("OnboardingContext is missing");
  return value;
}

function subscribeOnline(changed: () => void): () => void {
  let attached = false;
  let hiddenOnline: boolean | undefined;
  const attach = () => {
    if (attached) return;
    attached = true;
    window.addEventListener("online", changed);
    window.addEventListener("offline", changed);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    window.removeEventListener("online", changed);
    window.removeEventListener("offline", changed);
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
      hiddenOnline = navigator.onLine;
    } else {
      attach();
      const prev = hiddenOnline;
      hiddenOnline = undefined;
      if (prev !== undefined && navigator.onLine !== prev) changed();
    }
  });
  if (isPageHidden()) hiddenOnline = navigator.onLine;
  else attach();
  return () => {
    stopVisibility();
    detach();
  };
}

/** The webview's own network state (`navigator.onLine`, live through its online and offline
 * events), so the page can say the Mac is offline and drop the line by itself when it is back.
 * Rendered without a window (server markup), it reads online. */
export function useOnline(): boolean {
  return useSyncExternalStore(
    subscribeOnline,
    () => navigator.onLine,
    () => true,
  );
}

/** An image the host drew. A template mark takes the text color (a mask over `currentColor`); any
 * other image draws as is. No image keeps the slot, empty, so nothing moves when it arrives. */
export function HostIcon({
  image,
  className,
  label,
}: {
  image: HostImage | null | undefined;
  className: string;
  label?: string;
}) {
  if (image == null) return <span className={className} data-empty="" aria-hidden="true" />;
  if (image.template) {
    const style = {
      WebkitMaskImage: `url("${image.src}")`,
      maskImage: `url("${image.src}")`,
    } as CSSProperties;
    return (
      <span
        className={className}
        data-template=""
        style={style}
        role={label ? "img" : undefined}
        aria-label={label}
        aria-hidden={label ? undefined : "true"}
      />
    );
  }
  return <img className={className} src={image.src} alt={label ?? ""} draggable={false} />;
}
