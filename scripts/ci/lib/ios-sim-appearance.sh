# shellcheck shell=bash
# The system appearance for scripts/ci/cmux-next-ios-sim.sh's UI-test iPhones (sourced; no top-level work).
# Tested with a fake xcrun by tests/test_ios_sim_appearance.py.
#
# XCUIDevice.shared.appearance does nothing on a simulator whose appearance `simctl ui` never changed: testmanagerd
# writes the style pref (UserInterfaceStyleMode) without the notice SpringBoard waits for, logs "Timed out waiting
# for current user interface style to update", and the getter reads the pref back, so a test that set .dark reads
# .dark while every app and screenshot stays light. Seen on Xcode 27.2 and 26.6, iOS 27.2, 27.0 and 26.5, macOS 27
# and 26 (2026-12-04): every "dark" UI-test capture the fleet made was light. Once `simctl ui` has changed the
# appearance of the booted device twice (to the other look and back), every later XCUIDevice.appearance set reaches
# apps and SpringBoard, across reboots. One change was not enough on a device that was already dark.
# `simctl ui X` is a no-op when the device already shows X, so the steps below start from what it shows.

# sim_prime_appearance UDID [LOOK] [SET]: on a booted simulator, two real `simctl ui` changes that end on LOOK
# (light or dark, default light): from LOOK, the other look and back; from the other look, LOOK, the other and LOOK.
# Prints the appearance simctl reads after, fails unless it is LOOK.
sim_prime_appearance() {
  local udid=$1 look=${2:-light} set=${3:-} other value step
  case "$look" in
    light) other=dark ;;
    dark) other=light ;;
    *) echo "sim_prime_appearance: LOOK is light or dark, got '$look'" >&2; return 2 ;;
  esac
  local c=(xcrun simctl)
  [[ -z "$set" ]] || c+=(--set "$set")
  local steps=("$other" "$look")
  [[ "$("${c[@]}" ui "$udid" appearance 2>/dev/null)" != "$other" ]] || steps=("$look" "$other" "$look")
  for step in "${steps[@]}"; do
    "${c[@]}" ui "$udid" appearance "$step" >/dev/null 2>&1 || true
  done
  value="$("${c[@]}" ui "$udid" appearance 2>&1)" || true
  printf '%s\n' "$value"
  [[ "$value" == "$look" ]]
}
