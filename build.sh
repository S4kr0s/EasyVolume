#!/bin/zsh
# Builds EasyVolume.app into ./build and signs it (Apple Silicon). Usage: ./build.sh [--release [--local]]
set -euo pipefail; cd "$(dirname "$0")"; ROOT=$PWD
CODESIGN=${CODESIGN:-codesign} NOTARYTOOL=${NOTARYTOOL:-xcrun notarytool} STAPLER=${STAPLER:-xcrun stapler}
SPCTL=${SPCTL:-spctl} INSTALL_NAME_TOOL=${INSTALL_NAME_TOOL:-install_name_tool} OTOOL=${OTOOL:-otool} SECURITY=${SECURITY:-security}
fail() { print -u2 "build.sh: $*"; exit 1; }

RELEASE=0 LOCAL=0
for arg in "$@"; do
    case $arg in --release) RELEASE=1 ;; --local) LOCAL=1 ;; *) fail "unknown option $arg (use --release, --release --local)" ;; esac
done
(( LOCAL && !RELEASE )) && fail "--local only goes with --release"
(( LOCAL )) && [[ -n ${CI:-}${GITHUB_ACTIONS:-} ]] && fail "--local skips notarization and is refused in CI (CI or GITHUB_ACTIONS is set)"

VERSION=$(tr -d '[:space:]' < VERSION)
[[ $VERSION =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || fail "VERSION must be x.y.z, found '$VERSION'"
if [[ -n ${BUILD_NUMBER:-} ]]; then BUILD=$BUILD_NUMBER
else
    [[ $(git rev-parse --is-inside-work-tree 2>/dev/null) == true ]] || fail "not a git checkout: set BUILD_NUMBER, or build from a clone"
    [[ $(git rev-parse --is-shallow-repository) == false ]] || fail "shallow clone: commit count would be too low (git fetch --unshallow)"
    BUILD=$(git rev-list --count HEAD)
fi
[[ $BUILD =~ '^[1-9][0-9]*$' ]] || fail "build number must be a positive integer, found '$BUILD'"

PUBLIC_KEY="" NOTARY_ARGS=()
if (( RELEASE )); then
    PUBLIC_KEY=${SPARKLE_PUBLIC_KEY:-}
    [[ -z $PUBLIC_KEY && -f Resources/sparkle-public-key.txt ]] && PUBLIC_KEY=$(tr -d '[:space:]' < Resources/sparkle-public-key.txt)
    [[ -n $PUBLIC_KEY ]] || fail "SUPublicEDKey missing: set SPARKLE_PUBLIC_KEY or commit Resources/sparkle-public-key.txt"
    [[ -n ${SPARKLE_PRIVATE_KEY:-} ]] || fail "SPARKLE_PRIVATE_KEY missing: the appcast can't be signed"
    if (( !LOCAL )); then
        if [[ -n ${NOTARY_PROFILE:-} ]]; then NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
        elif [[ -n ${APPLE_API_KEY:-} && -n ${APPLE_API_ISSUER:-} && -n ${APPLE_API_KEY_PATH:-} ]]; then
            NOTARY_ARGS=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY" --issuer "$APPLE_API_ISSUER")
        else fail "notarization credentials missing: set NOTARY_PROFILE or APPLE_API_KEY/ISSUER/KEY_PATH (or --release --local)"
        fi
    fi
fi

identities() { $SECURITY find-identity -v -p codesigning | awk -F'"' -v kind="$1" 'index($2, kind) == 1 {print $2}'; }
IDENTITY=${SIGN_IDENTITY:-}
if [[ -z $IDENTITY ]]; then
    kind="Apple Development:"; (( RELEASE )) && kind="Developer ID Application:"
    MATCHES=("${(@f)$(identities "$kind")}"); MATCHES=(${MATCHES:#})
    if (( ${#MATCHES} == 1 )); then IDENTITY=${MATCHES[1]}
    elif (( RELEASE )); then fail "need exactly one Developer ID Application identity, found ${#MATCHES}:${(j:, :)MATCHES:+ ${(j:, :)MATCHES}}; set SIGN_IDENTITY"
    elif (( ${#MATCHES} == 0 )); then IDENTITY=-
    else fail "several Apple Development identities (${(j:, :)MATCHES}); set SIGN_IDENTITY"
    fi
elif (( RELEASE )) && [[ $IDENTITY != "Developer ID Application:"* ]]; then
    fail "SIGN_IDENTITY must be a Developer ID Application identity for --release"
fi

if [[ -n ${EASYVOLUME_BIN:-} ]]; then BIN=$EASYVOLUME_BIN
else swift build -c release --arch arm64; BIN="$(swift build -c release --arch arm64 --show-bin-path)/EasyVolume"
fi

APP=build/EasyVolume.app PLIST="$APP/Contents/Info.plist"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/EasyVolume"; cp Resources/Info.plist "$PLIST"
cp -R Resources/AppIcon.icns LICENSE THIRD_PARTY_NOTICES.md Resources/*.lproj "$APP/Contents/Resources/"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$PLIST"
plutil -replace CFBundleVersion -string "$BUILD" "$PLIST"
(( RELEASE )) && plutil -replace SUPublicEDKey -string "$PUBLIC_KEY" "$PLIST"

SPARKLE_FW=${SPARKLE_FRAMEWORK:-}
[[ -z $SPARKLE_FW ]] && SPARKLE_FW=$(find .build/artifacts -path '*macos*' -name Sparkle.framework -maxdepth 6 2>/dev/null | head -1 || true)
[[ -z $SPARKLE_FW ]] && SPARKLE_FW=$(find .build/artifacts -name Sparkle.framework -maxdepth 6 2>/dev/null | head -1 || true)
(( RELEASE )) && [[ ! -d $SPARKLE_FW ]] && fail "Sparkle.framework wasn't found (run swift build first)"
SIGN=($CODESIGN --force --options runtime --sign "$IDENTITY"); (( RELEASE )) && SIGN+=(--timestamp)
if [[ -n $SPARKLE_FW ]]; then
    mkdir -p "$APP/Contents/Frameworks"; ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"
    has_rpath() { $OTOOL -l "$APP/Contents/MacOS/EasyVolume" 2>/dev/null | grep -q ' path @executable_path/../Frameworks ' }
    has_rpath || $INSTALL_NAME_TOOL -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/EasyVolume" || fail "couldn't add the Frameworks search path for Sparkle"
    has_rpath || fail "the app has no Frameworks search path for Sparkle"
    FW="$APP/Contents/Frameworks/Sparkle.framework"
    "${SIGN[@]}" "$FW/Versions/B/XPCServices/Installer.xpc"
    "${SIGN[@]}" --preserve-metadata=entitlements "$FW/Versions/B/XPCServices/Downloader.xpc"
    "${SIGN[@]}" "$FW/Versions/B/Autoupdate"; "${SIGN[@]}" "$FW/Versions/B/Updater.app"; "${SIGN[@]}" "$FW"
fi

ENTITLEMENTS=Resources/EasyVolume.entitlements
"${SIGN[@]}" --entitlements "$ENTITLEMENTS" "$APP"
check_entitlements() {
    local signed want have
    signed=$($CODESIGN -d --entitlements - --xml "$1" 2>/dev/null) || fail "couldn't read the entitlements of ${1:t}"
    [[ -n $signed ]] || fail "codesign printed no entitlements for ${1:t}"
    want=$(plutil -convert json -o - "$ENTITLEMENTS")
    have=$(print -r -- "$signed" | plutil -convert json -o - - 2>/dev/null || print unreadable)
    print "entitlements of ${1:t}: $have"; [[ $have == $want ]] || fail "${1:t} entitlements differ from $ENTITLEMENTS ($have != $want)"
}
$CODESIGN --verify --deep --strict "$APP" || fail "codesign verification failed"
check_entitlements "$APP"
SIGNATURE=$($CODESIGN -dv "$APP" 2>&1)
[[ $SIGNATURE == *'flags='*'(runtime)'* || ($IDENTITY == - && $SIGNATURE == *'flags='*'(adhoc,runtime)'*) ]] || fail "hardened runtime is not enabled"
echo "Built $APP $VERSION ($BUILD), signed with: $IDENTITY"
(( RELEASE )) || exit 0

OUT=build/release ZIP="$OUT/EasyVolume-$VERSION.zip"
rm -rf "$OUT" && mkdir -p "$OUT"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
if (( LOCAL )); then print "NOT NOTARIZED: --release --local skips notarization"
else
    ditto -c -k --keepParent "$APP" "$WORK/submit.zip"
    RESULT=$($=NOTARYTOOL submit "$WORK/submit.zip" "${NOTARY_ARGS[@]}" --wait --output-format json) || fail "notarytool failed; nothing was packaged"
    STATUS=$(print -r -- "$RESULT" | plutil -extract status raw - 2>/dev/null || true)
    if [[ $STATUS != Accepted ]]; then
        ID=$(print -r -- "$RESULT" | plutil -extract id raw - 2>/dev/null || true)
        [[ -n $ID ]] && $=NOTARYTOOL log "$ID" "${NOTARY_ARGS[@]}" >&2 || true
        fail "notarization was not accepted (status: ${STATUS:-unreadable}); nothing was packaged"
    fi
    $=STAPLER staple "$APP" || fail "stapling failed"
fi
ditto -c -k --keepParent "$APP" "$ZIP"

mkdir "$WORK/check" && ditto -x -k "$ZIP" "$WORK/check"
$CODESIGN --verify --deep --strict "$WORK/check/EasyVolume.app" || fail "the zipped app fails codesign verification"
check_entitlements "$WORK/check/EasyVolume.app"
if (( LOCAL )); then print "notarization: untested"
else
    $=STAPLER validate "$WORK/check/EasyVolume.app" || fail "the zipped app has no valid notarization ticket"
    $SPCTL -a -t exec -vv "$WORK/check/EasyVolume.app" || fail "Gatekeeper rejects the zipped app"
fi

DOWNLOAD_PREFIX="https://github.com/S4kr0s/EasyVolume/releases/download/v$VERSION/"
GENERATE_APPCAST=${GENERATE_APPCAST:-$(find .build/artifacts -path '*/bin/generate_appcast' 2>/dev/null | head -1 || true)}
[[ -n $GENERATE_APPCAST && -x $GENERATE_APPCAST ]] || fail "Sparkle's generate_appcast wasn't found"
print -r -- "$SPARKLE_PRIVATE_KEY" | "$GENERATE_APPCAST" --ed-key-file - --download-url-prefix "$DOWNLOAD_PREFIX" -o "$OUT/appcast.xml" "$OUT" || fail "generate_appcast failed"
SHIPPED_KEY=$(plutil -extract SUPublicEDKey raw "$WORK/check/EasyVolume.app/Contents/Info.plist" 2>/dev/null || true)
[[ -n $SHIPPED_KEY ]] || fail "the zipped app has no SUPublicEDKey"
[[ $SHIPPED_KEY == "$PUBLIC_KEY" ]] || fail "the zipped app's SUPublicEDKey isn't the release public key"
swift "$ROOT/Scripts/verify-appcast.swift" "$OUT/appcast.xml" "$ZIP" "$SHIPPED_KEY" "$DOWNLOAD_PREFIX" || fail "appcast signature mismatch"
echo "Release ready: $ZIP and $OUT/appcast.xml"
