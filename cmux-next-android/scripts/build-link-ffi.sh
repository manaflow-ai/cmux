#!/usr/bin/env bash
# Generate the Android bindings for the exact workspace and lock used by iOS.
# Requires the NDK, cargo-ndk and the two Android Rust targets (see FFI.md).
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
out="${CMUX_ANDROID_LINK_OUT:-$here/.generated/link-ffi}"
mkdir -p "$out/kotlin" "$out/jni"
out="$(cd "$out" && pwd)"
cd "$here/../cmux-next-ios/rust"

# Keep the verifier's Java support synchronized with the transitive Rust dependency.
verifier="$(awk '/^name = "rustls-platform-verifier-android"$/ {getline; print $3}' Cargo.lock | tr -d '"')"
if [[ $verifier != 0.2.0 ]]; then
    echo "Update the pinned Android TLS verifier checksum for $verifier" >&2
    exit 1
fi
verifier_url="https://raw.githubusercontent.com/rustls/rustls-platform-verifier/maven-archive/android-release-support/maven/org/rustls/rustls-platform-verifier/$verifier/rustls-platform-verifier-$verifier.aar"
curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$verifier_url" -o "$out/verifier.aar.tmp"
(cd "$out" && echo 'aa021794230fbc2f0be355999e2cf67398dd563de066a2e17001ffbd0b69101b  verifier.aar.tmp' | shasum -a 256 -c -)
mv "$out/verifier.aar.tmp" "$out/rustls-platform-verifier.aar"

# Preserve the viewer and deep link C ABIs that the Kotlin JNA adapters call.
# UniFFI reads the full ELF symbol table before the final strip.
symbols_to_keep=(cmux_deep_link_call cmux_deep_link_free)
while IFS= read -r symbol; do
    symbols_to_keep+=("$symbol")
done < <(sed -nE 's/.* (cmux_screen_[a-z_]+)\(.*/\1/p;s/.*\*(cmux_screen_[a-z_]+)\(.*/\1/p' \
    ../../cmux-tui/crates/cmux-rd-core/include/cmux_screen_kit.h)
[[ ${#symbols_to_keep[@]} -gt 2 ]] || { echo "Missing screen viewer ABI" >&2; exit 1; }
flags="${RUSTFLAGS-} -C link-arg=-Wl,-z,max-page-size=16384"
for name in "${symbols_to_keep[@]}"; do
    flags+=" -C link-arg=-Wl,-u,$name"
done
RUSTFLAGS="$flags" cargo ndk -t arm64-v8a -t x86_64 --platform 28 --no-strip -o "$out/jni" \
    build --release --locked --lib -p cmux-mobile-link-ffi

# Read metadata from the target library, without running target code on the build host.
cargo run --locked -p cmux-mobile-link-ffi --features bindgen --bin uniffi-bindgen -- \
    generate --library "$out/jni/arm64-v8a/libcmux_mobile_link_ffi.so" \
    --language kotlin --no-format --out-dir "$out/kotlin"
binding="$out/kotlin/uniffi/cmux_mobile_link_ffi/cmux_mobile_link_ffi.kt"
test -s "$binding"
# UniFFI 0.31.1 applies kotlin.rename to crate-root error fields but misses
# WorkspacesListError in its own module. Rename only that exception's
# payload and converter, leaving Throwable.message and the wire ABI intact.
awk '
    /^sealed class WorkspacesListException:/ { in_error = 1 }
    /^public object FfiConverterTypeWorkspacesListError / { in_error = 2 }
    in_error {
        gsub(/`message`/, "`detail`")
        sub(/"message=/, "\"detail=")
        if (/`detail`/) ++refs
    }
    in_error == 2 && /^}/ { in_error = 0 }
    { print }
    END { if (in_error || refs != 4) exit 1 }
' "$binding" > "$binding.tmp" || { echo "Check the generated WorkspacesListException" >&2; exit 1; }
mv "$binding.tmp" "$binding"

# Both target libraries must export every function the generated Kotlin calls.
imports="$(sed -nE 's/^[[:space:]]*external fun ([[:alnum:]_]+)\(.*/\1/p' "$binding")"
[[ -n "$imports" ]] || { echo "No Kotlin imports found" >&2; exit 1; }
exports_needed="$(printf '%s\n' "${symbols_to_keep[@]}" Java_dev_cmux_android_LinkTransport_initialize "$imports" | sort -u)"
tools=("${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME}"/toolchains/llvm/prebuilt/*/bin)
for abi in arm64-v8a x86_64; do
    lib="$out/jni/$abi/libcmux_mobile_link_ffi.so"
    "${tools[0]}/llvm-strip" --strip-unneeded "$lib"
    loads="$("${tools[0]}/llvm-readelf" -lW "$lib" | awk '$1 == "LOAD" {print $NF}')"
    while read -r align; do
        if [[ ! "$align" =~ ^0x[[:xdigit:]]+$ ]] || (( align < 16384 )); then
            echo "$lib needs 16 KiB ELF alignment, got ${align:-no LOAD segments}" >&2
            exit 1
        fi
    done <<< "$loads"
    symbols="$("${tools[0]}/llvm-nm" -D --defined-only "$lib" | awk '{print $NF}' | sort -u)"
    missing="$(comm -23 <(echo "$exports_needed") <(echo "$symbols"))"
    [[ -z "$missing" ]] || { printf '%s lacks native exports:\n%s\n' "$abi" "$missing" >&2; exit 1; }
done
