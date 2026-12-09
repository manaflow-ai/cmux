#!/usr/bin/env bash
# The purpose strings (NS*UsageDescription) and launch screen a shipping cmux-next-ios app must carry.
# Prints one line per missing key (empty output: all present); exits 0 either way, 2 on bad usage.
#
# usage: cmux-next-ios/scripts/check-usage-strings.sh <CmuxMobileApp.app>
#
# testflight-build.sh runs the built commit's copy of this file (built_checker), never the
# INTERNAL builder's own: the builder runs from rc/cnx-ios-builder, which moves only when an
# admin fast-forwards it. #74637 (I56) took the microphone key out of Release and #74625 taught
# feat-cmux-next's testflight-build.sh that, but the builder's stale copy kept demanding
# NSMicrophoneUsageDescription, so every cmux INTERNAL nightly after 275b63c4 failed signing
# (runs 47431947551, 47434374724). Which keys an app needs follows its code, so it is read here.
set -euo pipefail

app=${1:?usage: check-usage-strings.sh <CmuxMobileApp.app>}
info="$app/Info.plist"
[[ -f $info ]] || { echo "check-usage-strings.sh: no $info" >&2; exit 2; }

has_key() {  # <key>: present as a string or as a dictionary/array
  plutil -extract "$1" raw "$info" >/dev/null 2>&1 || plutil -extract "$1" xml1 -o /dev/null "$info" >/dev/null 2>&1
}

for k in NSCameraUsageDescription NSPhotoLibraryUsageDescription NSPhotoLibraryAddUsageDescription \
    NSLocalNetworkUsageDescription UILaunchScreen; do
  has_key "$k" || echo "$k"
done

# The microphone and speech purpose strings follow the binary (I56, Aziz 2026-12-03: voice is
# removed from the iPhone app's v1). Release configurations compile voice out and carry neither
# key; a binary that links the microphone or speech API without its key is what App Store Connect
# rejects after the upload (ITMS-90683), so that is reported here.
exe=$(plutil -extract CFBundleExecutable raw "$info" 2>/dev/null || basename "$app" .app)
bins=("$app/$exe")
for fw in "$app"/Frameworks/*.framework; do [[ -d $fw ]] && bins+=("$fw/$(basename "$fw" .framework)"); done
mic=0 speech=0
for bin in "${bins[@]}"; do
  [[ -f $bin ]] || continue
  LC_ALL=C grep -aqE '_OBJC_CLASS_\$_(AVAudioRecorder|AVAudioApplication)|requestRecordPermission' "$bin" && mic=1
  LC_ALL=C grep -aqF '_OBJC_CLASS_$_SFSpeechRecognizer' "$bin" && speech=1
done
if (( mic )) && ! plutil -extract NSMicrophoneUsageDescription raw "$info" >/dev/null 2>&1; then
  echo "NSMicrophoneUsageDescription (the binary links the microphone API)"
fi
if (( speech )) && ! plutil -extract NSSpeechRecognitionUsageDescription raw "$info" >/dev/null 2>&1; then
  echo "NSSpeechRecognitionUsageDescription (the binary links speech recognition)"
fi
exit 0
