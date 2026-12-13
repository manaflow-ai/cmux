# shellcheck shell=bash
# A fleet step never launches a cmux bundle that could take the host's tailnet down with it.
#
#   cmux_fleet_launch_guard APP
#
# On a fleet Mac whose tunnel is Tailscale.app's (the macsys app's network extension, a VPN configuration in the
# system's Network Extension preferences), a launched cmux build that carries a Network Extension was followed within
# a second by `Missing a signature for <config id>` in Tailscale and `stopTunnel: "configurationRemoved"`: the VPN
# configuration was deleted, the host left the tailnet, and nothing on the host can bring it back without a person's
# Allow or a new auth key (handbook: tunnel-rides-the-gui-apps-extension; two hosts, 2026-11-24 and 2026-12-11).
#
# So, only in a fleet step (CMUX_CI_STEP_KEY set):
#   - a bundle that asks for a Network Extension or a system extension, or ships one (Contents/Library/
#     SystemExtensions, or a PlugIns/*.appex whose extension point is com.apple.networkextension.*), is refused
#     before launch, exit 1. cmux-next ships none (sign-cmux-bundle.sh refuses them); a build that has one is not
#     the product under test, and a fleet host is not the place to install it.
#   - when the host's tunnel still rides Tailscale.app's extension (a Tailscale VPN service in `scutil --nc list`
#     and no standalone tailscaled), one TAILNET-AT-RISK line names it, so a host that drops off right after a
#     launch is traced to that launch from the step's log. The repair is `fleet tailscaled-standalone HOST`.
# A person's own shell (no CMUX_CI_STEP_KEY) is never refused.
# Stand-ins for tests: CMUX_GUARD_CODESIGN, CMUX_GUARD_SCUTIL, CMUX_GUARD_PGREP, CMUX_GUARD_PLISTBUDDY.

# The reason APP carries a Network Extension or system extension, or nothing when it carries none.
cmux_bundle_vpn_reason() {
  local app="$1" codesign="${CMUX_GUARD_CODESIGN:-/usr/bin/codesign}" buddy="${CMUX_GUARD_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
  local ents point appex
  if [[ -d "$app/Contents/Library/SystemExtensions" ]] && [[ -n "$(ls -A "$app/Contents/Library/SystemExtensions" 2>/dev/null)" ]]; then
    echo "it ships a system extension (Contents/Library/SystemExtensions)"; return 0
  fi
  for appex in "$app"/Contents/PlugIns/*.appex; do
    [[ -f "$appex/Contents/Info.plist" ]] || continue
    point="$("$buddy" -c "Print :NSExtension:NSExtensionPointIdentifier" "$appex/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$point" == com.apple.networkextension.* ]]; then
      echo "it ships a Network Extension ($(basename "$appex"), $point)"; return 0
    fi
  done
  if [[ -x "$codesign" ]]; then
    ents="$("$codesign" -d --entitlements :- "$app" 2>/dev/null || true)"
    if printf '%s\n' "$ents" | grep -q "com.apple.developer.networking.networkextension"; then
      echo "its entitlements ask for a Network Extension (com.apple.developer.networking.networkextension)"; return 0
    fi
    if printf '%s\n' "$ents" | grep -q "com.apple.developer.system-extension.install"; then
      echo "its entitlements ask to install a system extension (com.apple.developer.system-extension.install)"; return 0
    fi
  fi
  return 0
}

# True when this host's tunnel is Tailscale.app's extension: a Tailscale VPN service and no standalone tailscaled.
cmux_tailnet_rides_app_extension() {
  local scutil="${CMUX_GUARD_SCUTIL:-/usr/sbin/scutil}" pgrep="${CMUX_GUARD_PGREP:-/usr/bin/pgrep}"
  [[ -x "$scutil" ]] || return 1
  "$scutil" --nc list 2>/dev/null | grep -qi "io\.tailscale\.ipn" || return 1
  ! "$pgrep" -x tailscaled >/dev/null 2>&1
}

cmux_fleet_launch_guard() {
  local app="$1" reason
  [[ -n "${CMUX_CI_STEP_KEY:-}" ]] || return 0
  reason="$(cmux_bundle_vpn_reason "$app")"
  if [[ -n "$reason" ]]; then
    echo "fleet launch guard: refusing to launch $(basename "$app") in a fleet step: $reason. A cmux build with a Network Extension launched on a fleet Mac deleted the host's Tailscale VPN configuration (handbook: tunnel-rides-the-gui-apps-extension). Build it without the extension, or run it on a Mac that is not a fleet host." >&2
    return 1
  fi
  if cmux_tailnet_rides_app_extension; then
    echo "TAILNET-AT-RISK: this host's tunnel is Tailscale.app's network extension (no standalone tailscaled); launching $(basename "$app"). If the host drops off the tailnet now, this launch is the first suspect. Repair: fleet tailscaled-standalone HOST." >&2
  fi
  return 0
}
