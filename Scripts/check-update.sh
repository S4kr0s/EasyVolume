#!/bin/bash
# End-to-end Sparkle update test on copies of ./build.sh --release --local.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
[ "${1:-}" = "--identity" ] && [ -n "${2:-}" ] || { echo "usage: check-update.sh --identity <identity> [app]" >&2; exit 2; }
identity="$2" source_app="${3:-$root/build/EasyVolume.app}" tools="$root/.build/artifacts/sparkle/Sparkle/bin" domain=de.sakros.EasyVolume.UpdateTest
[ -d "$source_app" ] || { echo "no $source_app; run ./build.sh --release --local first" >&2; exit 1; }
[ -x "$tools/sign_update" ] || { echo "sign_update not found; run swift build first" >&2; exit 1; }
made="$(mktemp -d "${TMPDIR:-/tmp}/easyvolume update.XXXXXX")" && [ -d "$made" ] && tmp="$(cd "$made" && pwd -P)" &&
    [ -n "$tmp" ] && [ "$tmp" != "/" ] && [ "$tmp" != "$root" ] || { echo "couldn't make a temp folder" >&2; exit 1; }
installed="$tmp/Installed Apps/EasyVolume.app" server_pid="" passed=0 failed=0
cleanup() {
    pkill -f "$installed/Contents" 2>/dev/null
    [ -n "$server_pid" ] && { kill "$server_pid" 2>/dev/null; wait "$server_pid" 2>/dev/null; }
    pkill -f "$tmp/" 2>/dev/null; defaults delete "$domain" >/dev/null 2>&1
    rm -f "$HOME/Library/Preferences/$domain.plist"; rm -rf "$tmp"
}
trap cleanup EXIT
pass() { echo "PASS  $*"; passed=$((passed + 1)); }
fail() { echo "FAIL  $*"; failed=$((failed + 1)); }
check() { local m="$1"; shift; "$@" && pass "$m" || fail "$m"; }
wait_for() { local s="$1"; shift; for _ in $(seq "$((s * 2))"); do "$@" && return 0; sleep 0.5; done; return 1; }

openssl genpkey -algorithm ed25519 -out "$tmp/throwaway.pem" 2>/dev/null
openssl pkey -in "$tmp/throwaway.pem" -outform DER | tail -c 32 | base64 > "$tmp/private.b64"
key=$(openssl pkey -in "$tmp/throwaway.pem" -pubout -outform DER | tail -c 32 | base64)
port=$((20000 + RANDOM % 20000)) feed="http://127.0.0.1:$port/appcast.xml"

copy() {
    local app="$tmp/$1/EasyVolume.app" plist="$tmp/$1/EasyVolume.app/Contents/Info.plist"
    mkdir -p "$tmp/$1" && ditto "$source_app" "$app" || return 1
    plutil -replace CFBundleIdentifier -string "$domain" "$plist"
    plutil -replace CFBundleShortVersionString -string "$2" "$plist"
    plutil -replace CFBundleVersion -string "$3" "$plist"
    plutil -replace SUFeedURL -string "$feed" "$plist"
    plutil -replace SUPublicEDKey -string "$key" "$plist"
    codesign --force --sign "$identity" --options runtime --timestamp=none "$app" 2>"$tmp/sign-$1.log" && codesign --verify --deep --strict "$app"
}
copy old 1.0.0 100 || { echo "making 1.0.0 failed"; cat "$tmp/sign-old.log"; exit 1; }
copy new 1.0.1 101 || { echo "making 1.0.1 failed"; cat "$tmp/sign-new.log"; exit 1; }

mkdir -p "$tmp/www"; zip="$tmp/good.zip"; ditto -c -k --keepParent "$tmp/new/EasyVolume.app" "$zip"
signature=$("$tools/sign_update" --ed-key-file "$tmp/private.b64" "$zip")
cat > "$tmp/www/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>EasyVolume</title>
<item><title>1.0.1</title><sparkle:version>101</sparkle:version><sparkle:shortVersionString>1.0.1</sparkle:shortVersionString><sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
<pubDate>$(date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate><enclosure url="http://127.0.0.1:$port/EasyVolume-1.0.1.zip" $signature type="application/octet-stream"/></item></channel></rss>
XML
cp "$zip" "$tmp/www/EasyVolume-1.0.1.zip"
check "archive signature verifies" "$tools/sign_update" --verify --ed-key-file "$tmp/private.b64" "$zip" "$(sed -E 's/.*edSignature="([^"]+)".*/\1/' <<<"$signature")" >/dev/null 2>&1

python3 -m http.server "$port" --bind 127.0.0.1 --directory "$tmp/www" >"$tmp/server.log" 2>&1 &
server_pid=$!
check "appcast served on 127.0.0.1" wait_for 10 curl -sf "$feed" -o /dev/null

install_old() { pkill -f "$installed/Contents" 2>/dev/null; rm -rf "$installed"; mkdir -p "$(dirname "$installed")"; ditto "$tmp/old/EasyVolume.app" "$installed"; }
version_on_disk() { /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$installed/Contents/Info.plist" 2>/dev/null; }
app_pid() { pgrep -f "$installed/Contents/MacOS/EasyVolume" | head -1; }
app_gone() { [ -z "$(app_pid)" ]; }
quit_app() { kill -TERM "$(app_pid)" 2>/dev/null; wait_for 15 app_gone; }
has_version() { [ "$(version_on_disk)" = "$1" ]; }
overdue() {
    defaults delete "$domain" >/dev/null 2>&1; defaults write "$domain" SUHasLaunchedBefore -bool YES
    defaults write "$domain" SUEnableAutomaticChecks -bool YES; defaults write "$domain" SUAutomaticallyUpdate -bool "$1"
    defaults write "$domain" SULastCheckTime -date "2020-01-01 00:00:00 +0000"
}
cat > "$tmp/front.swift" <<'SWIFT'
import CoreGraphics
let sys: Set<String> = ["Window Server","Dock","SystemUIServer","Control Center","Notification Center","universalAccessAuthWarn","UserNotificationCenter","SecurityAgent","loginwindow","WindowManager"]
let wins = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
    .filter { ($0[kCGWindowLayer as String] as? Int) == 0 && !sys.contains($0[kCGWindowOwnerName as String] as? String ?? "") }
    .map { "\($0[kCGWindowOwnerName as String] as? String ?? "?") \($0[kCGWindowOwnerPID as String] as? Int ?? 0) \($0[kCGWindowNumber as String] as? Int ?? 0)" }
print(wins.first ?? "none")
SWIFT
swiftc -O -o "$tmp/front" "$tmp/front.swift" 2>/dev/null
front_is_app() { local pid; pid="$(app_pid)"; [ -n "$pid" ] && "$tmp/front" | grep -q "^EasyVolume $pid "; }

for language in en de; do
    install_old; overdue NO; : > "$tmp/server.log"; open -n "$installed" --args -AppleLanguages "($language)"
    check "[$language] scheduled check fetched the appcast" wait_for 30 grep -q "GET /appcast.xml" "$tmp/server.log"
    if wait_for 20 front_is_app; then
        pass "[$language] update alert came to the front"; sleep 1
        [ -n "${SHOTS:-}" ] && mkdir -p "$SHOTS" && screencapture -x -o -l"$("$tmp/front" | awk '{print $3}')" "$SHOTS/update-alert-$language.png" 2>/dev/null && echo "      screenshot: $SHOTS/update-alert-$language.png"
    else fail "[$language] update alert came to the front (front: $("$tmp/front"))"; fi
    quit_app; check "[$language] nothing installed without consent" has_version 1.0.0
done

cp "$zip" "$tmp/www/EasyVolume-1.0.1.zip" && printf 'tampered' >> "$tmp/www/EasyVolume-1.0.1.zip"
install_old; overdue YES; : > "$tmp/server.log"; open -n "$installed"
check "downloaded the tampered 1.0.1" wait_for 40 grep -q "GET /EasyVolume-1.0.1.zip" "$tmp/server.log"
sleep 5; quit_app; sleep 10; check "tampered 1.0.1 refused (still 1.0.0)" has_version 1.0.0

cp "$zip" "$tmp/www/EasyVolume-1.0.1.zip"
install_old; overdue YES; : > "$tmp/server.log"; open -n "$installed"
check "downloaded 1.0.1" wait_for 40 grep -q "GET /EasyVolume-1.0.1.zip" "$tmp/server.log"
sleep 5; quit_app; check "installed 1.0.1 on quit" wait_for 60 has_version 1.0.1
check "updated app is validly signed" codesign --verify --deep --strict "$installed" 2>/dev/null
echo "$passed passed, $failed failed"; [ "$failed" = 0 ]
