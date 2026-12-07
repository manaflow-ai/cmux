function toDataUri(svg: string): string {
  return `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg.trim())}`;
}

export const AGENT_ICON_DATA_URIS: Record<string, string> = {
  claude: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none">
    <rect width="24" height="24" rx="6" fill="#D97757"/>
    <path d="M12 4.8v14.4M4.8 12h14.4M6.9 6.9l10.2 10.2M17.1 6.9L6.9 17.1M9.2 5.4l5.6 13.2M14.8 5.4L9.2 18.6M5.4 9.2l13.2 5.6M5.4 14.8l13.2-5.6" stroke="#FFF7F2" stroke-width="1.55" stroke-linecap="round"/>
    <circle cx="12" cy="12" r="2.2" fill="#D97757"/>
  </svg>`),
  codex: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none">
    <rect width="24" height="24" rx="6" fill="#18191D" stroke="rgba(255,255,255,0.16)"/>
    <g stroke="#F4F5F8" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round">
      <circle cx="12" cy="8.2" r="3.1"/>
      <circle cx="15.3" cy="10.1" r="3.1"/>
      <circle cx="15.3" cy="13.9" r="3.1"/>
      <circle cx="12" cy="15.8" r="3.1"/>
      <circle cx="8.7" cy="13.9" r="3.1"/>
      <circle cx="8.7" cy="10.1" r="3.1"/>
    </g>
    <circle cx="12" cy="12" r="2.1" fill="#18191D"/>
  </svg>`),
  copilot: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none">
    <rect width="24" height="24" rx="6" fill="#1B2230" stroke="rgba(255,255,255,0.16)"/>
    <path d="M7.2 10.6c0-2.5 2.1-4.3 4.8-4.3s4.8 1.8 4.8 4.3v3.2c0 1.4-1.1 2.5-2.5 2.5h-4.6c-1.4 0-2.5-1.1-2.5-2.5v-3.2Z" stroke="#DCE6FF" stroke-width="1.4"/>
    <circle cx="10.1" cy="12.2" r="1.15" fill="#7CC4FF"/>
    <circle cx="13.9" cy="12.2" r="1.15" fill="#7CC4FF"/>
  </svg>`),
  opencode: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none">
    <rect width="24" height="24" rx="6" fill="#13161B" stroke="rgba(255,255,255,0.16)"/>
    <rect x="6.2" y="6.2" width="11.6" height="11.6" rx="2.2" stroke="#E5E9F0" stroke-width="1.6"/>
    <rect x="9.3" y="9.3" width="5.4" height="5.4" rx="1" fill="#E5E9F0"/>
  </svg>`),
  antigravity: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 24 24" fill="none">
    <defs>
      <linearGradient id="ag" x1="4" y1="4" x2="20" y2="20" gradientUnits="userSpaceOnUse">
        <stop stop-color="#60A5FA"/>
        <stop offset="0.55" stop-color="#818CF8"/>
        <stop offset="1" stop-color="#C084FC"/>
      </linearGradient>
    </defs>
    <rect width="24" height="24" rx="6" fill="#131726" stroke="rgba(255,255,255,0.16)"/>
    <path d="M12 5.2c.6 3.5 3.3 6.2 6.8 6.8-3.5.6-6.2 3.3-6.8 6.8-.6-3.5-3.3-6.2-6.8-6.8 3.5-.6 6.2-3.3 6.8-6.8Z" fill="url(#ag)"/>
  </svg>`),
};

export const BROWSER_ICON_DATA_URIS: Record<string, string> = {
  chrome: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 36 36" fill="none">
    <circle cx="18" cy="18" r="16" fill="#F8FAFC"/>
    <path d="M18 2a16 16 0 0 1 13.86 8H18a8 8 0 0 0-6.93 4L5.6 4.5A15.95 15.95 0 0 1 18 2Z" fill="#EA4335"/>
    <path d="M5.6 4.5 11.07 14A8 8 0 0 0 18 26l-5.5 9.5A16 16 0 0 1 5.6 4.5Z" fill="#34A853"/>
    <path d="M31.86 10A16 16 0 0 1 12.5 35.5L18 26a8 8 0 0 0 0-16h13.86Z" fill="#FBBC05"/>
    <circle cx="18" cy="18" r="7.2" fill="#FFFFFF"/>
    <circle cx="18" cy="18" r="5.6" fill="#4285F4"/>
  </svg>`),
  arc: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 36 36" fill="none">
    <defs>
      <linearGradient id="arc" x1="4" y1="4" x2="32" y2="32" gradientUnits="userSpaceOnUse">
        <stop stop-color="#4F7DFF"/>
        <stop offset="0.55" stop-color="#6D5BFF"/>
        <stop offset="1" stop-color="#FF7A9C"/>
      </linearGradient>
    </defs>
    <rect x="2" y="2" width="32" height="32" rx="9" fill="url(#arc)"/>
    <path d="M9.5 25.5c1.5-8.2 4.6-14 8.5-14s7 5.8 8.5 14" stroke="#FFFFFF" stroke-width="3.2" stroke-linecap="round"/>
    <path d="M12.5 21.5c1.8-1.4 9.2-1.4 11 0" stroke="#FFFFFF" stroke-width="2.4" stroke-linecap="round"/>
  </svg>`),
  safari: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 36 36" fill="none">
    <defs>
      <linearGradient id="saf" x1="18" y1="2" x2="18" y2="34" gradientUnits="userSpaceOnUse">
        <stop stop-color="#38BDF8"/>
        <stop offset="1" stop-color="#1D6BFF"/>
      </linearGradient>
    </defs>
    <circle cx="18" cy="18" r="16" fill="url(#saf)"/>
    <circle cx="18" cy="18" r="13.2" stroke="rgba(255,255,255,0.45)" stroke-width="1" stroke-dasharray="1.5 2.6"/>
    <path d="M25.6 10.4 19.9 19.9 16.1 16.1l9.5-5.7Z" fill="#FF4B4B"/>
    <path d="M10.4 25.6 16.1 16.1 19.9 19.9l-9.5 5.7Z" fill="#FFFFFF"/>
    <circle cx="18" cy="18" r="1.4" fill="#E2E8F0"/>
  </svg>`),
  brave: toDataUri(`<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 36 36" fill="none">
    <defs>
      <linearGradient id="brv" x1="18" y1="4" x2="18" y2="33" gradientUnits="userSpaceOnUse">
        <stop stop-color="#FF7A2F"/>
        <stop offset="1" stop-color="#E12D39"/>
      </linearGradient>
    </defs>
    <path d="M18 4 29.5 9.2 27.6 23.4 18 32 8.4 23.4 6.5 9.2 18 4Z" fill="url(#brv)"/>
    <path d="M12.5 13.5 18 11.4l5.5 2.1-1.3 4.8-4.2 3.1-4.2-3.1-1.3-4.8Z" fill="#FFFFFF" fill-opacity="0.92"/>
  </svg>`),
};
