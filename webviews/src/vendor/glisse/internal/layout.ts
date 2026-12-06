// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { useEffect, useLayoutEffect } from "react";

/**
 * `useLayoutEffect` where there's a page to lay out. On a server there's
 * none, and React 18 warns of a layout effect there: it's a plain effect,
 * which doesn't run there either.
 */
export const useLayout: typeof useLayoutEffect = typeof document === "undefined" ? useEffect : useLayoutEffect;
