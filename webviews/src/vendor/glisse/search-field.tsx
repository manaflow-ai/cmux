// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { forwardRef, type ForwardRefExoticComponent, type RefAttributes } from "react";

import { Input, type InputProps } from "./input";

export type SearchFieldProps = Omit<InputProps, "type">;

const magnifier = (
  <svg viewBox="0 0 16 16" fill="none" stroke="currentColor" strokeWidth={1.2} strokeLinecap="round" aria-hidden>
    <circle cx="7" cy="7.25" r="4.6" />
    <path d="m10.4 10.65 3.1 3.1" />
  </svg>
);

/** An `Input` for searching: a magnifier icon, a "Search" placeholder and, once it has text, a button that clears it. */
export const SearchField: ForwardRefExoticComponent<SearchFieldProps & RefAttributes<HTMLInputElement>> = /* @__PURE__ */ forwardRef<
  HTMLInputElement,
  SearchFieldProps
>(function SearchField({ icon = magnifier, placeholder = "Search", ...props }, ref) {
  return <Input ref={ref} type="search" icon={icon} placeholder={placeholder} {...props} />;
});
