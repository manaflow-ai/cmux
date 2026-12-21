# Help > Feature Flags: Staff Flags panel & `cmux flags` CLI

- Section: Help > Feature Flags / CLI (`cmux flags ls|set|unset|reset`)
- Mac sends: `GET`/`PATCH`/`DELETE /v1/me/flags` on `CloudConfiguration.relayAPIBaseURL()` (`StaffFlagsService`, `StaffFlagsSettingsView`), shown only when server returns `staff_eligible == true`
- Phone: none yet; no staff flag override panel on iPhone
- State: missing
- Notes: Staff-only internal rollout/debugging control backed by `cmux-platform#4173` (`/v1/me/flags`). Non-staff users see no UI on either platform. Adding an equivalent server-gated Staff Flags section to iPhone Settings is a follow-up.
