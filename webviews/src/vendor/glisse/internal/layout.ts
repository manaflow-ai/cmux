import { useEffect, useLayoutEffect } from "react";

/**
 * `useLayoutEffect` where there's a page to lay out. On a server there's
 * none, and React 18 warns of a layout effect there: it's a plain effect,
 * which doesn't run there either.
 */
export const useLayout: typeof useLayoutEffect = typeof document === "undefined" ? useEffect : useLayoutEffect;
