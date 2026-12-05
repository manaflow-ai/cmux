// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { useCallback, useEffect, useRef, useState } from "react";

export function useControllable<T, U extends T = T>(
  value: T | undefined,
  defaultValue: T,
  onChange: ((value: U) => void) | undefined,
): [T, (next: U) => void] {
  const [uncontrolled, setUncontrolled] = useState(defaultValue);
  const controlled = value !== undefined;
  const handler = useRef(onChange);

  useEffect(() => {
    handler.current = onChange;
  });

  const set = useCallback(
    (next: U) => {
      if (!controlled) setUncontrolled(next);
      handler.current?.(next);
    },
    [controlled],
  );

  return [controlled ? value : uncontrolled, set];
}
