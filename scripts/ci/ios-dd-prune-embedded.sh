#!/usr/bin/env bash
# ios-dd-prune-embedded.sh DERIVED_DATA...
#
# Removes the embedded app extensions (PlugIns/ and Extensions/) of every app in each kept Xcode
# DerivedData's Build/Products before an incremental build, so the build's embed phase copies in
# exactly the extensions of the project it builds now.
#
# Why: a kept DerivedData builds many branches in turn (cmux-next-ios-sim.sh). Xcode never
# deletes the products of a target the current project no longer has, so an extension one branch
# embedded stays in the next branch's CmuxMobileApp.app/PlugIns. 2026-12-15: #84834's
# CmuxMobileWidgetExtension.appex (dev.cmux.mobile.widgets, built untagged) stayed in a later
# `handoff tag=ios-upload-progress` build of a head with no widget target; the app was
# dev.cmux.mobile.ios-upload-progress, and `simctl install` refused it: "Mismatched bundle IDs.
# Failed to set app extension placeholders ... Failed to create promise." (IXErrorDomain 2).
#
# The current targets' extensions are built in Build/Products/<config>/*.appex, not here; only the
# copies inside the app go, and the next build copies and signs them again (a few seconds).
# A missing DERIVED_DATA (a cold build) is fine. Prints one line per app it pruned.
set -euo pipefail

for dd in "$@"; do
  [[ -d "$dd/Build/Products" ]] || continue
  for app in "$dd"/Build/Products/*/*.app; do
    [[ -d "$app" ]] || continue
    pruned=()
    for sub in PlugIns Extensions; do
      [[ -e "$app/$sub" ]] || continue
      while IFS= read -r ext; do pruned+=("$(basename "$ext")"); done < <(
        find "$app/$sub" -mindepth 1 -maxdepth 1 -name '*.appex' | sort)
      rm -rf "${app:?}/$sub"
    done
    [[ ${#pruned[@]} -eq 0 ]] ||
      echo "ios-dd-prune-embedded: ${app#"$dd"/Build/Products/}: removed ${pruned[*]} (the build embeds the current targets again)"
  done
done
