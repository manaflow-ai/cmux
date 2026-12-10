# shellcheck shell=bash
# The system keyboard on scripts/ci/cmux-next-ios-sim.sh's and ios-live's iPhones (sourced; no top-level work).
# Tested with a fake xcrun by tests/test_ios_sim_keyboard.py.
#
# The first time a new simulator shows the keyboard, iOS covers it with the slide-to-type (QuickPath) card,
# "Speed up your typing", until someone taps Continue. It eats the taps a UI test sends to keys and to the view
# under it (keyboard-P0 cell c1, ChatBottomPin's interactive dismiss, 2026-12-04). iOS shows it while the
# keyboard preference DidShowContinuousPathIntroduction (domain com.apple.keyboard.preferences, the iOS 27.2
# runtime's UIKitCore) is not set; setting it before the first keyboard means the card never shows.

sim_keyboard_domain=com.apple.keyboard.preferences
sim_keyboard_intro_key=DidShowContinuousPathIntroduction

# sim_skip_keyboard_intro UDID [SET]: on a booted simulator, marks the slide-to-type card as already shown.
# Prints what the preference reads back; fails unless it is 1.
sim_skip_keyboard_intro() {
  local udid=$1 set=${2:-} value
  local c=(xcrun simctl)
  [[ -z "$set" ]] || c+=(--set "$set")
  "${c[@]}" spawn "$udid" defaults write "$sim_keyboard_domain" "$sim_keyboard_intro_key" -bool true >/dev/null 2>&1 || true
  value="$("${c[@]}" spawn "$udid" defaults read "$sim_keyboard_domain" "$sim_keyboard_intro_key" 2>&1)" || true
  printf '%s\n' "$value"
  [[ "$value" == 1 ]]
}
