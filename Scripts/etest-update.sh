#!/bin/bash
# EasyTests suite easyvolume.update: builds a Developer ID signed app here (./build.sh --release --local:
# no notarization, nothing uploaded or published, throwaway Sparkle keys) and runs check-update.sh on copies of it.
set -euo pipefail
cd "$(dirname "$0")/.."
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' 'index($2, "Developer ID Application:") == 1 {print $2}' | sort -u)}
[ -n "$identity" ] && [ "$(grep -c . <<<"$identity")" = 1 ] || { echo "etest-update: need exactly one Developer ID Application identity in the keychain, or SIGN_IDENTITY" >&2; exit 2; }
keys="$(mktemp -d "${TMPDIR:-/tmp}/easyvolume keys.XXXXXX")"; trap 'rm -rf "$keys"' EXIT
openssl genpkey -algorithm ed25519 -out "$keys/throwaway.pem" 2>/dev/null
SPARKLE_PRIVATE_KEY=$(openssl pkey -in "$keys/throwaway.pem" -outform DER | tail -c 32 | base64) \
SPARKLE_PUBLIC_KEY=$(openssl pkey -in "$keys/throwaway.pem" -pubout -outform DER | tail -c 32 | base64) \
BUILD_NUMBER=${BUILD_NUMBER:-100} SIGN_IDENTITY="$identity" ./build.sh --release --local
Scripts/check-update.sh --identity "$identity" build/EasyVolume.app
