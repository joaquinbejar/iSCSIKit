#!/bin/bash
# Publishes a version: scripts/release.sh APP VERSION NOTES.md ENDURANCE.log
#
# Run it on the commit to publish, already merged and pushed to main. APP is the
# signed and notarized app that was tested. It stops at the first condition that
# does not hold:
#   - clean tree, on main, equal to origin/main, with that version;
#   - the eight test suites pass here, none skipped;
#   - ENDURANCE.log ends in SOAK OK, for 72 hours or more and with this same daemon;
#   - the app and the DMG are signed, notarized and stapled;
#   - what GitHub serves is the DMG that was uploaded.
# SIGN_IDENTITY and NOTARY_PROFILE name the certificate and the notarytool profile.
set -euo pipefail
[ $# = 4 ] || { sed -n '2,14p' "$0"; exit 2; }
app=$1 version=$2 notes=$3 log=$4
: "${SIGN_IDENTITY:?}" "${NOTARY_PROFILE:?}"
cd "$(dirname "$0")/.."
fail() { echo "error: $*" >&2; exit 1; }
hash_of() { codesign -dvvv "$1" 2>&1 | grep '^CDHash='; }

[ -z "$(git status --porcelain)" ] || fail "the tree has changes"
git fetch -q origin
[ "$(git branch --show-current)" = main ] && [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "this is not origin/main"
for plist in "$app/Contents/Info.plist" "$app/Contents/Library/iSCSIKitDaemon.app/Contents/Info.plist"; do
    [ "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version" ] || fail "$plist is not $version"
done

last=$(tail -1 "$log")
[[ $last == "SOAK OK $(hash_of "$app/Contents/Library/iSCSIKitDaemon.app") "* ]] || fail "the endurance test did not pass with this daemon"
hours=$(sed -E 's/.*"hours": ([0-9]+).*/\1/' <<< "$last")
[ "$hours" -ge 72 ] || fail "the endurance test lasted $hours hours"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
bash scripts/run-tests.sh | tee "$work/tests"
[ "$(grep -c '^ok ' "$work/tests")" = 8 ] || fail "not every suite passed"

codesign --verify --deep --strict "$app"
xcrun stapler validate -q "$app" || fail "the app is not notarized"
dmg=$work/iSCSIKit-$version.dmg
mkdir "$work/root" "$work/download"
ditto "$app" "$work/root/iSCSIKit.app"
ln -s /Applications "$work/root/Applications"
hdiutil create -quiet -volname "iSCSIKit $version" -srcfolder "$work/root" -format UDZO "$dmg"
codesign -s "$SIGN_IDENTITY" --timestamp "$dmg"
xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple -q "$dmg"
spctl -a -t open --context context:primary-signature "$dmg"

sum=$(shasum -a 256 "$dmg" | cut -d' ' -f1)
{ cat "$notes"; printf '\nSHA-256 of `iSCSIKit-%s.dmg`: `%s`\n' "$version" "$sum"; } > "$work/notes.md"
gh release create "v$version" "$dmg" --target "$(git rev-parse HEAD)" --title "iSCSIKit v$version" --notes-file "$work/notes.md" --latest
gh release download "v$version" -D "$work/download"
[ "$(shasum -a 256 "$work/download/"*.dmg | cut -d' ' -f1)" = "$sum" ] || fail "the published DMG is not the one uploaded"
echo "published v$version"
