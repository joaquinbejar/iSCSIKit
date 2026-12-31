#!/bin/bash
# Uses the app's windows in English and Spanish: see main.swift.
# usage: run.sh DIR   (the PNGs stay in DIR)
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$1
bundle="$out/window.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
sources=()
for file in App/*.swift; do [[ $file == */iSCSIKitApp.swift ]] || sources+=("$file"); done
swiftc -swift-version 6 -module-name window -target arm64-apple-macos15.0 "${sources[@]}" \
    Daemon/Sources/ISCSIKitCore/{TargetSecrets,KnownDisks,Control,Probe}.swift Tests/Window/main.swift \
    -o "$bundle/MacOS/window"
xcrun xcstringstool compile App/Localizable.xcstrings --output-directory "$bundle/Resources"
plutil -create xml1 "$bundle/Info.plist"
plutil -insert CFBundleIdentifier -string test.iscsikit.window "$bundle/Info.plist"
plutil -insert CFBundleExecutable -string window "$bundle/Info.plist"
plutil -insert CFBundleDevelopmentRegion -string en "$bundle/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$bundle/Info.plist"
swift build --package-path Daemon --scratch-path "$out/daemon" --product iscsikitd > "$out/daemon.log" 2>&1
helper=$(swift build --package-path Daemon --scratch-path "$out/daemon" --show-bin-path)/iscsikitd

python3 Tests/fake-target/fake_target.py > "$out/open.log" 2>&1 & open=$!
python3 Tests/fake-target/fake_target.py --power-on --chap me made-up-pass1 > "$out/chap.log" 2>&1 & chap=$!
trap 'kill $open $chap 2>/dev/null' EXIT
port() {
    for _ in {1..50}; do
        grep -m1 -o '^port [0-9]*' "$1" | cut -d' ' -f2 && return
        sleep 0.2
    done
    return 1
}
open_port=$(port "$out/open.log")
chap_port=$(port "$out/chap.log")
languages=()
for language in en es; do
    "$bundle/MacOS/window" "$out" $language "$helper" "$open_port" "$chap_port" -AppleLanguages "($language)" &
    languages+=($!)
done
for pid in "${languages[@]}"; do wait "$pid"; done
echo "windows OK"
