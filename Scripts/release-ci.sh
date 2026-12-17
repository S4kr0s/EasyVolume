#!/bin/zsh
# CI release wrapper: sets up a throwaway keychain + API key, runs ./build.sh --release, cleans up.
set -euo pipefail
cd "$(dirname "$0")/.."
SECURITY=${SECURITY:-security}

missing=()
for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_P8 SPARKLE_PRIVATE_KEY; do
    [[ -n ${(P)name:-} ]] || missing+=$name
done
(( ${#missing} == 0 )) || { print -u2 "release-ci.sh: missing secrets: ${(j:, :)missing}"; exit 1; }

version=$(tr -d '[:space:]' < VERSION)
[[ ${GITHUB_REF_NAME:-} == "v$version" ]] || { print -u2 "release-ci.sh: tag ${GITHUB_REF_NAME:-(none)} doesn't match VERSION $version"; exit 1; }

WORK=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/easyvolume-release.XXXXXX")
KEYCHAIN="$WORK/release.keychain-db" KEYCHAIN_PASSWORD=$(uuidgen)
cleanup() { "$SECURITY" delete-keychain "$KEYCHAIN" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

print -r -- "$APPLE_CERTIFICATE" | base64 --decode > "$WORK/devid.p12"
"$SECURITY" create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
"$SECURITY" set-keychain-settings -lut 3600 "$KEYCHAIN"
"$SECURITY" unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
"$SECURITY" import "$WORK/devid.p12" -k "$KEYCHAIN" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
"$SECURITY" set-key-partition-list -S apple-tool:,apple: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" > /dev/null
"$SECURITY" list-keychains -d user -s "$KEYCHAIN" ${(f)"$("$SECURITY" list-keychains -d user | tr -d '"' | sed 's/^ *//')"}

print -r -- "$APPLE_API_KEY_P8" > "$WORK/AuthKey.p8"
export APPLE_API_KEY_PATH="$WORK/AuthKey.p8"
unset NOTARY_PROFILE

./build.sh --release
for asset in "build/release/EasyVolume-$version.zip" build/release/appcast.xml; do
    [[ -s $asset ]] || { print -u2 "release-ci.sh: build.sh left no $asset"; exit 1; }
done
